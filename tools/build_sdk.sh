#!/bin/bash
# usage: build_sdk.sh <clang-resource-include-dir> <out.zip>   (macos runner with Xcode)
# Builds sdk.zip = iPhoneOS.sdk subset (usr/include, all .tbd stubs, curated framework Headers) + clang/include.
# PERSONAL-USE ONLY: contains Apple SDK files; never commit or redistribute.
set -euo pipefail
RES=$1; OUTZIP=$2; HOSTFRONT=${3:-}; PREMODS=${4:-}
SDK=$(realpath $(xcrun --sdk iphoneos --show-sdk-path))
T=$(mktemp -d); D=$T/iPhoneOS.sdk; mkdir -p $D $T/clang
cp -R $RES $T/clang/include
cp $SDK/SDKSettings.json $D/
cp -R $SDK/usr/include $D/usr_include_tmp && mkdir -p $D/usr && mv $D/usr_include_tmp $D/usr/include
# every .tbd stub (small text files) keeps linking resolvable incl. re-exports
(cd $SDK && find . -name '*.tbd' | tar -cf - -T -) | tar -xf - -C $D
for S in $SDK/System/Library/Frameworks/*.framework; do
  f=$(basename $S)
  [ -d $S/Headers ] || continue
  mkdir -p $D/System/Library/Frameworks/$f
  cp -R $S/Headers $D/System/Library/Frameworks/$f/
done
# Swift: stdlib + overlay modules and per-framework Modules dirs (swiftmodule/swiftinterface/modulemap)
if [ -d $SDK/usr/lib/swift ]; then mkdir -p $D/usr/lib/swift && cp -R $SDK/usr/lib/swift/. $D/usr/lib/swift/; fi
for S in $SDK/System/Library/Frameworks/*.framework; do
  f=$(basename $S); [ -d $S/Modules ] || continue
  mkdir -p $D/System/Library/Frameworks/$f; cp -R $S/Modules $D/System/Library/Frameworks/$f/
done
python3 $(dirname $0)/strip_macros.py $D | tail -15
# swift resource dir: shims + clang builtin headers (frontend -resource-dir)
TC=$(dirname $(xcrun --find swift-frontend))/..
mkdir -p $T/swiftres/clang
echo "TC=$TC"; ls $TC/lib/swift | head -30
SH=$(find $TC/lib/swift $TC/lib -maxdepth 2 -name shims -type d 2>/dev/null | head -1); echo "SH=$SH"
cp -RL "$SH" $T/swiftres/shims || echo "shims copy failed"
cp -RL "$RES" $T/swiftres/clang/include || echo "clang include copy failed"
ls $T/swiftres $T/swiftres/clang | head
# Binary Swift modules from the patched interfaces, so the phone deserializes instead of building them.
if [ "$HOSTFRONT" = "xcode" ]; then HOSTFRONT=$(xcrun -f swift-frontend); fi
if [ -n "$HOSTFRONT" ] && [ -x "$HOSTFRONT" ]; then
  echo "== emitting binary Swift modules (host frontend: $HOSTFRONT)"
  bash $(dirname $0)/build_modules.sh "$HOSTFRONT" "$D" "$T/swiftres" || echo "MODULE EMISSION FAILED: sdk.zip ships interfaces only"
else
  echo "== no host frontend given: sdk.zip ships interfaces only"
fi
if [ -n "$PREMODS" ] && [ -d "$PREMODS" ]; then
  echo "== installing prebuilt modules from $PREMODS"
  N=0
  while IFS= read -r M; do
    if [ -z "$M" ]; then continue; fi
    REL=${M#$PREMODS/}
    mkdir -p "$D/$(dirname "$REL")"
    if cp "$M" "$D/$REL"; then N=$((N+1)); fi
  done <<< "$(find "$PREMODS" -name '*-apple-ios.swiftmodule')"
  echo "prebuilt modules installed: $N"
fi
du -sh $T/swiftres
du -sh $D/usr/lib/swift 2>/dev/null; du -sh $D/System/Library/Frameworks/*/Modules 2>/dev/null | sort -h | tail -8
du -sh $D $T/clang
(cd $T && zip -qry -X "$OUTZIP" iPhoneOS.sdk clang swiftres)
ls -la "$OUTZIP"
