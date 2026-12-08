#!/bin/bash
# usage: build_sdk.sh <clang-resource-include-dir> <out.zip>   (macos runner with Xcode)
# Builds sdk.zip = iPhoneOS.sdk subset (usr/include, all .tbd stubs, curated framework Headers) + clang/include.
# PERSONAL-USE ONLY: contains Apple SDK files; never commit or redistribute.
set -euo pipefail
RES=$1; OUTZIP=$2
SDK=$(realpath $(xcrun --sdk iphoneos --show-sdk-path))
T=$(mktemp -d); D=$T/iPhoneOS.sdk; mkdir -p $D $T/clang
cp -R $RES $T/clang/include
cp $SDK/SDKSettings.json $D/
cp -R $SDK/usr/include $D/usr_include_tmp && mkdir -p $D/usr && mv $D/usr_include_tmp $D/usr/include
# every .tbd stub (small text files) keeps linking resolvable incl. re-exports
(cd $SDK && find . -name '*.tbd' -print0 | cpio -pdm0 $D 2>/dev/null)
FW="Foundation CoreFoundation UIKit CoreGraphics QuartzCore CoreText CoreImage ImageIO Metal MetalKit AVFoundation AudioToolbox CoreAudio CoreMedia CoreVideo WebKit Security SystemConfiguration CoreLocation CoreMotion UserNotifications Photos PhotosUI StoreKit AVKit GameController MapKit Accelerate CoreData Network UniformTypeIdentifiers CFNetwork MobileCoreServices Contacts EventKit LocalAuthentication CoreBluetooth SafariServices AuthenticationServices AdSupport AppTrackingTransparency BackgroundTasks CoreHaptics CoreML Vision SpriteKit SceneKit AudioUnit CoreServices OpenGLES"
for f in $FW; do
  S=$SDK/System/Library/Frameworks/$f.framework
  [ -d $S/Headers ] || { echo "no headers: $f"; continue; }
  mkdir -p $D/System/Library/Frameworks/$f.framework
  cp -R $S/Headers $D/System/Library/Frameworks/$f.framework/
  [ -d $S/PrivateHeaders ] || true
done
du -sh $D $T/clang
(cd $T && zip -qry -X "$OUTZIP" iPhoneOS.sdk clang)
ls -la "$OUTZIP"
