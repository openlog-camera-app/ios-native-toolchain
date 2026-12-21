#!/bin/bash
# Which Xcode on this image ships an arm64 iOS Swift interface, and which Swift version stamps it?
# The lift needs an interface and a binary module from one compiler; Xcode 26.3 ships neither for arm64.
set -uo pipefail
for X in /Applications/Xcode*.app; do
  DEVP=$X/Contents/Developer
  SDKS=$DEVP/Platforms/iPhoneOS.platform/Developer/SDKs
  SDK=$(ls -d "$SDKS"/iPhoneOS*.sdk 2>/dev/null | tail -1)
  FRONT=$DEVP/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend
  VER=$("$FRONT" -version 2>/dev/null | head -1)
  [ -n "${SDK:-}" ] || { echo "$(basename "$X"): no iPhoneOS SDK"; continue; }
  TCLIB=$DEVP/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift
  PM=$(ls -d "$TCLIB"/iphoneos/prebuilt-modules/*/ 2>/dev/null | tail -1)
  A64_IF=$(find "$SDK" -name 'arm64-apple-ios.swiftinterface' 2>/dev/null | wc -l | tr -d ' ')
  A64_MOD=$(find "$SDK" -name 'arm64-apple-ios.swiftmodule' 2>/dev/null | wc -l | tr -d ' ')
  PM64=$( [ -n "${PM:-}" ] && find "$PM" -name 'arm64-apple-ios.swiftmodule' 2>/dev/null | wc -l | tr -d ' ' || echo 0)
  PME=$( [ -n "${PM:-}" ] && find "$PM" -name 'arm64e-apple-ios.swiftmodule' 2>/dev/null | wc -l | tr -d ' ' || echo 0)
  echo "$(basename "$X" .app) | $(basename "${SDK%.sdk}") | $VER | sdk arm64 iface=$A64_IF mod=$A64_MOD | prebuilt arm64=$PM64 arm64e=$PME"
done
echo "MATRIX_DONE"
