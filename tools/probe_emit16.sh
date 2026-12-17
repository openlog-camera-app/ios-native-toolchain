set +uo pipefail
# Fast path: keep the 16.4 SDK's arm64 interfaces, but emit the core binary modules with Apple's own 6.2.4
# frontend (Xcode 26.3) stamped swift-6.2.4-RELEASE, so the phone deserializes them instead of rebuilding them.
X16=/Applications/Xcode_16.4.app
X26=/Applications/Xcode_26.3.app
export DEVELOPER_DIR=$X16/Contents/Developer
sudo xcode-select -s "$X16" 2>/dev/null || true
SDK16=$(xcrun --sdk iphoneos --show-sdk-path)
RES16="$(xcrun clang -print-resource-dir)/include"
FRONT=$X26/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend
echo "== SDK: $SDK16"
echo "== emitter: $($FRONT -version 2>&1 | head -1)"
echo "== selected xcode: $(xcodebuild -version | head -1)"

export SWIFT_SERIALIZATION_TAG=swift-6.2.4-RELEASE
export MODULE_LIST=tools/module-list-core.txt
OUTZIP=$PWD/sdk-emit16.zip
bash tools/build_sdk.sh "$RES16" "$OUTZIP" "$FRONT" "" 2>&1 | tail -30
echo "BUILD_SDK_RC=${PIPESTATUS[0]}"
[ -f "$OUTZIP" ] || { echo "FATAL no zip"; exit 1; }
T=$(mktemp -d); unzip -q "$OUTZIP" -d "$T" || { echo "FATAL unpack"; exit 1; }
echo "== binary modules shipped: $(find "$T/iPhoneOS.sdk" -name '*-apple-ios.swiftmodule' -type f | wc -l | tr -d ' ')"
for M in $(find "$T/iPhoneOS.sdk" -name 'arm64-apple-ios.swiftmodule' -type f | head -6); do
  echo "-- $M ($(ls -l "$M" | awk '{print $5}') bytes)"
  strings -a "$M" | grep -m3 -E '^swift-6|Apple Swift version|swiftlang-6' | sed 's/^/     /'
done
echo "== the interface stamp still shipped:"; grep -m1 'swift-compiler-version' "$T/iPhoneOS.sdk/usr/lib/swift/Swift.swiftmodule/arm64-apple-ios.swiftinterface"
echo "== zip: $(ls -l "$OUTZIP" | awk '{print $5}') bytes"
echo "EMIT16_DONE"
