#!/bin/bash
# Simulator screenshots on a machine that is not GitHub's macOS pool. The app's UI-only variant needs no
# toolchain: project.base.yml alone builds it, and -uidemo seeds the screens with data.
set -uo pipefail
ROOT=$PWD
. "$(cd "$(dirname "$0")" && pwd)/ci_env.sh"
ci_header

mkdir -p shots
cd app
cp project.base.yml project.yml
which xcodegen || brew install xcodegen
xcodegen generate
xcodebuild -project NativeIPA.xcodeproj -scheme NativeIPA -configuration Debug -sdk iphonesimulator \
  -derivedDataPath simbuild CODE_SIGNING_ALLOWED=NO ARCHS=arm64 ONLY_ACTIVE_ARCH=YES build > sim-build.log 2>&1
echo "xcodebuild rc=$?"
tail -5 sim-build.log
APP=$(find simbuild -name NativeIPA.app -path '*Debug-iphonesimulator*' | head -1)
echo "APP=$APP"
[ -n "$APP" ] || { echo "FAIL: no simulator app built"; exit 0; }
# `simctl | grep | head -1` takes SIGPIPE from simctl under pipefail; read the list first, then pick.
DEVLIST=$(xcrun simctl list devices available 2>/dev/null || true)
DEV=$(printf '%s\n' "$DEVLIST" | grep -E 'iPhone [0-9]+' | sed -n '1p' | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
[ -n "$DEV" ] || { echo "FAIL: no simulator device"; xcrun simctl list devices available | head -20; exit 0; }
echo "DEVICE=$DEV"
xcrun simctl boot "$DEV" || true
xcrun simctl bootstatus "$DEV" -b | tail -2
xcrun simctl install "$DEV" "$APP"
BID=dev.nativeipa.app
for mode in home logs; do
  xcrun simctl terminate "$DEV" $BID 2>/dev/null || true
  xcrun simctl launch "$DEV" $BID -uidemo $mode
  sleep 15
  xcrun simctl io "$DEV" screenshot "$ROOT/shots/${mode}.png"
  # A blank capture is a real answer only if the app really drew nothing: relaunch once and look again, so a slow
  # first launch cannot be mistaken for a broken screen.
  size=$(stat -f%z "$ROOT/shots/${mode}.png" 2>/dev/null || echo 0)
  echo "$mode first capture: $size bytes"
  if [ "$size" -lt 40000 ]; then
    echo "$mode looks blank; relaunching once"
    xcrun simctl terminate "$DEV" $BID 2>/dev/null || true
    sleep 2
    xcrun simctl launch "$DEV" $BID -uidemo $mode
    sleep 15
    xcrun simctl io "$DEV" screenshot "$ROOT/shots/${mode}.png"
    echo "$mode second capture: $(stat -f%z "$ROOT/shots/${mode}.png" 2>/dev/null || echo 0) bytes"
  fi
done
ls -la "$ROOT/shots"
