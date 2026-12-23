#!/bin/bash
# Build the subset the way Xcode 26.3 actually ships it.
#
# Xcode 26.3's iPhoneOS SDK carries no Swift interfaces at all, and its toolchain carries the iOS Swift stdlib
# only as arm64e binary modules under usr/lib/swift/iphoneos/prebuilt-modules/<sdk>. So: headers, .tbd stubs,
# modulemaps and clang resources come from build_sdk.sh, and the Swift modules come from that prebuilt tree,
# copied into the SDK's own usr/lib/swift where the compiler looks for them.
#
# usage: build_subset26.sh [xcode path] [out.zip] [expected swift version]
set -uo pipefail
. "$(cd "$(dirname "$0")" && pwd)/ci_env.sh"
ci_header
# The default used to be a hardcoded Xcode_26.3.app, which is not the name of the app on a Codemagic image.
X=${1:-}
[ -n "$X" ] || X=$(pick_xcode) || { echo "FATAL no Xcode under $XCODE_ROOT"; exit 1; }
[ -d "$X" ] || { echo "FATAL no Xcode at $X"; exit 1; }
echo "xcode selected: $X"
OUTZIP=${2:-$PWD/sdk26.zip}
STAMP=${3:-6.2.4}
case "$OUTZIP" in /*) ;; *) OUTZIP="$PWD/$OUTZIP" ;; esac
export DEVELOPER_DIR=$X/Contents/Developer
SDK=$(xcrun --sdk iphoneos --show-sdk-path) || { echo "FATAL no iPhoneOS SDK under $X"; exit 1; }
FRONT=$X/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend
TCLIB=$X/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift
PM=$(ls -d "$TCLIB"/iphoneos/prebuilt-modules/*/ 2>/dev/null | tail -1)
RES=$(xcrun clang -print-resource-dir)/include
[ -d "$SDK" ] || { echo "FATAL no SDK"; exit 1; }
[ -n "${PM:-}" ] || { echo "FATAL no prebuilt-modules tree under $TCLIB/iphoneos"; exit 1; }
echo "== xcode: $X"; xcodebuild -version | head -2
echo "== sdk: $SDK"
echo "== prebuilt modules: $PM ($(ls "$PM" | wc -l | tr -d ' ') entries)"
echo "== frontend: $("$FRONT" -version | head -1)"
HERE=$(cd "$(dirname "$0")" && pwd)
bash "$HERE/build_sdk.sh" "$RES" "$OUTZIP" "" "" || { echo "FATAL build_sdk.sh failed"; exit 1; }

T=$(mktemp -d); unzip -q "$OUTZIP" -d "$T" || { echo "FATAL the subset zip does not unpack"; exit 1; }
D=$T/iPhoneOS.sdk
mkdir -p "$D/usr/lib/swift"
cp -R "$PM"/. "$D/usr/lib/swift/" || { echo "FATAL could not copy the prebuilt modules"; exit 1; }
# The app puts this directory first on the import path. With the interface beside the module the compiler
# prefers the interface and rebuilds it (minutes on a phone, and a crash on this subset); through a
# binaries-only directory the same default invocation loads the module in about three seconds.
mkdir -p "$D/binmods"
for m in "$D"/usr/lib/swift/*.swiftmodule; do
  n=$(basename "$m"); mkdir -p "$D/binmods/$n"
  cp "$m"/*-apple-ios.swiftmodule "$D/binmods/$n"/ 2>/dev/null
done
for f in "$D"/System/Library/Frameworks/*/Modules/*.swiftmodule; do
  [ -d "$f" ] || continue
  n=$(basename "$f"); mkdir -p "$D/binmods/$n"
  cp "$f"/*-apple-ios.swiftmodule "$D/binmods/$n"/ 2>/dev/null
done
# Apple's 6.2.0 interfaces are kept, but not where the compiler will choose them: with an interface beside the
# module, `-emit-module` type-checks the interface and our compiler segfaults on it (rc=139, 124 MB peak, no
# message - the same crash the device showed). Moving them to <sdk>/ifaces keeps every file in the zip while
# leaving the module as the only candidate for the search path.
mkdir -p "$D/ifaces"
moved=0
while IFS= read -r f; do
  rel=${f#$D/}
  mkdir -p "$D/ifaces/$(dirname "$rel")"
  mv "$f" "$D/ifaces/$rel" && moved=$((moved+1))
done <<< "$(find "$D/usr/lib/swift" "$D/System/Library/Frameworks" "$D/System/Library/SubFrameworks" "$D/System/Library/PrivateFrameworks" -name '*-apple-ios.swiftinterface' 2>/dev/null)"
echo "== interfaces moved out of the module directories into ifaces/: $moved"
echo "== binmods: $(find "$D/binmods" -name '*-apple-ios.swiftmodule' | wc -l | tr -d ' ') modules, $(find "$D/binmods" -name '*.swiftinterface' | wc -l | tr -d ' ') interfaces"
echo "== binary Swift modules in the subset: $(find "$D/usr/lib/swift" -maxdepth 2 -name '*-apple-ios.swiftmodule' | wc -l | tr -d ' ')"
echo "== Swift.swiftmodule holds: $(ls "$D/usr/lib/swift/Swift.swiftmodule" 2>/dev/null | tr '\n' ' ')"
echo "== interfaces anywhere in the subset: $(find "$D" -name '*.swiftinterface' | wc -l | tr -d ' ')"
rm -f "$OUTZIP"
( cd "$T" && zip -qry -X "$OUTZIP" iPhoneOS.sdk clang swiftres ) || { echo "FATAL rezip failed"; exit 1; }
unzip -tq "$OUTZIP" > /dev/null || { echo "FATAL the subset zip fails its integrity check"; exit 1; }
echo "== subset zip: $(stat -f%z "$OUTZIP" 2>/dev/null || stat -c%s "$OUTZIP") bytes"
python3 "$HERE/sdk_stamp_check.py" "$OUTZIP" "$STAMP" || { echo "FATAL stamp check failed"; exit 1; }

echo "== can the subset alone compile for arm64, with no -I?"
W=$T/probe; mkdir -p "$W"
printf 'import Swift\nimport Foundation\npublic func f() -> Int { 42 }\n' > "$W/P.swift"
t0=$(date +%s)
( cd "$W" && "$FRONT" -c -parse-as-library -module-name P -target arm64-apple-ios15.0 -sdk "$D" \
    -resource-dir "$T/swiftres" -module-cache-path "$W/cache" -Xcc -fmodules-cache-path="$W/cache" \
    -Xcc -isysroot -Xcc "$D" -Rmodule-loading P.swift -o "$W/p.o" ) > "$W/p.log" 2>&1
echo "   rc=$? in $(( $(date +%s) - t0 ))s  rebuilds=$(grep -ac 'rebuilding module' "$W/p.log")"
echo "   Swift source: $(grep -a "source:" "$W/p.log" | grep -a "'Swift'" | head -1 | sed 's/.*source:/source:/' | cut -c1-150)"
echo "   errors: $(grep -a 'error:' "$W/p.log" | head -2 | tr '\n' ' ' | cut -c1-200)"
echo "SUBSET26_DONE"
