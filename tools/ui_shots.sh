#!/bin/bash
# Build the UI-only simulator variant (no odcc toolchain) and capture preview screenshots in light + dark.
set -euo pipefail
ROOT=$PWD
sudo xcode-select -s /Applications/Xcode_16.4.app
which xcodegen || brew install xcodegen
mkdir -p $ROOT/shots
cd app
cp project.base.yml project.yml
xcodegen generate
xcodebuild -project NativeIPA.xcodeproj -scheme NativeIPA -configuration Debug -sdk iphonesimulator -derivedDataPath simbuild \
  CODE_SIGNING_ALLOWED=NO ARCHS=x86_64 ONLY_ACTIVE_ARCH=YES build 2>&1 | tail -25
APP=$(find simbuild -name NativeIPA.app -path '*Debug-iphonesimulator*' | head -1); echo "APP=$APP"
xcrun simctl list devices available | grep -i iphone | head -8
DEV=$(xcrun simctl list devices available | grep -E 'iPhone 16 Pro \(' | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
[ -n "$DEV" ] || DEV=$(xcrun simctl list devices available | grep -i 'iPhone' | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
echo "DEVICE=$DEV"
xcrun simctl boot $DEV || true
xcrun simctl bootstatus $DEV -b | tail -2
xcrun simctl install $DEV "$APP"
BID=dev.nativeipa.app
for ap in light dark; do
  xcrun simctl ui $DEV appearance $ap
  for mode in home running success error snippet logs; do
    xcrun simctl terminate $DEV $BID 2>/dev/null || true
    xcrun simctl launch $DEV $BID -uidemo $mode
    sleep 4
    xcrun simctl io $DEV screenshot $ROOT/shots/${mode}-${ap}.png
  done
done
ls -la $ROOT/shots
