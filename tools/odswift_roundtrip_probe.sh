#!/bin/bash
# Does odswift accept a module odswift itself built? Build a trivial module with our own frontend, then import it
# with SWIFT_FORCE_MODULE_LOADING=only-serialized so the interface fallback is impossible. If this fails, every
# claim about rebuilding the SDK's modules is premature.
# usage: odswift_roundtrip_probe.sh <run-id-holding-swfront-mac> [limit-seconds]
set -uo pipefail
FRONT_RUN=${1:?run id holding the swfront-mac artifact}
LIMIT=${2:-300}
ROOT=$PWD
mkdir -p timing && cd timing
python3 - "$FRONT_RUN" <<'PY'
import json, os, subprocess, sys
run = sys.argv[1]; tok = os.environ.get("GITHUB_TOKEN",""); repo = os.environ["GITHUB_REPOSITORY"]
out = subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                      "https://api.github.com/repos/%s/actions/runs/%s/artifacts" % (repo, run)], capture_output=True, text=True).stdout
ids = {a["name"]: a["id"] for a in json.loads(out).get("artifacts", [])}
if "swfront-mac" not in ids:
    print("FATAL no swfront-mac artifact in run %s (have: %s)" % (run, ", ".join(ids) or "none")); sys.exit(1)
subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                "-o","swf.zip","https://api.github.com/repos/%s/actions/artifacts/%d/zip" % (repo, ids["swfront-mac"])], check=True)
print("downloaded swfront-mac", os.path.getsize("swf.zip"), "bytes")
PY
mkdir -p swf && unzip -qo swf.zip -d swf
FRONT=$ROOT/timing/swf/swfront-mac/bin/swift-frontend
chmod +x "$FRONT" || { echo "FATAL no swfront-mac frontend"; exit 1; }
echo "== our frontend:"; "$FRONT" -version
W=$ROOT/timing/rt; mkdir -p "$W/mods"
# The swfront-mac artifact carries no host stdlib of its own, so point it at the one the runner has. If odswift
# refuses Apple's stdlib modules too, that is the revision wall again, and it is worth seeing explicitly.
HOSTRES=/Applications/Xcode_26.3.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift
echo "== host stdlib: $HOSTRES"; ls "$HOSTRES" 2>/dev/null | head -5
cat > "$W/Trivial.swift" <<'SW'
public func answer() -> Int { 42 }
SW
cat > "$W/Use.swift" <<'SW'
import Trivial
public func useIt() -> Int { answer() }
SW
run_limited() { local log=$1; shift; "$@" > "$log" 2>&1 & local pid=$! w=0
  while kill -0 "$pid" 2>/dev/null; do sleep 1; w=$((w+1)); if [ "$w" -ge "$LIMIT" ]; then kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; return 124; fi; done; wait "$pid"; }
echo "== build Trivial.swiftmodule with our own frontend (host triple: this frontend is x86_64)"
t0=$(date +%s)
run_limited /tmp/rt-build.log "$FRONT" -emit-module -parse-as-library -module-name Trivial \
  -target x86_64-apple-macosx15.0 -resource-dir "$HOSTRES" -emit-module-path "$W/mods/Trivial.swiftmodule" "$W/Trivial.swift"
echo "   rc=$? in $(( $(date +%s) - t0 ))s"; tail -3 /tmp/rt-build.log
echo "-- revision strings stored in the module:"; strings -a "$W/mods/Trivial.swiftmodule" | grep -E "swift-|swiftlang-" | head -5
echo "== import it with only-serialized (no interface fallback possible)"
t0=$(date +%s)
( cd "$W" && run_limited /tmp/rt-use.log env SWIFT_FORCE_MODULE_LOADING=only-serialized "$FRONT" -c -parse-as-library \
    -module-name Use -target x86_64-apple-macosx15.0 -resource-dir "$HOSTRES" -I "$W/mods" -Rmodule-loading -Rmodule-interface-rebuild \
    "$W/Use.swift" -o /tmp/rt-use.o )
echo "   rc=$? in $(( $(date +%s) - t0 ))s"
echo "-- source: lines:"; grep -a "source:" /tmp/rt-use.log | head -5
echo "-- errors:"; grep -a "error:" /tmp/rt-use.log | head -5
echo "-- tail:"; tail -4 /tmp/rt-use.log
