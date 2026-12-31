#!/bin/bash
# usage: build_sdk.sh <clang-resource-include-dir> <out.zip>   (macos runner with Xcode)
# Builds sdk.zip = iPhoneOS.sdk subset (usr/include, all .tbd stubs, curated framework Headers) + clang/include.
# PERSONAL-USE ONLY: contains Apple SDK files; never commit or redistribute.
set -euo pipefail
RES=$1; OUTZIP=$2; HOSTFRONT=${3:-}; PREMODS=${4:-}
# A relative OUTZIP was resolved inside the mktemp dir while the ls ran in the original cwd, so a stale
# file elsewhere made a failed build look green. Make it absolute up front and replace, never update.
case "$OUTZIP" in /*) ;; *) OUTZIP="$PWD/$OUTZIP" ;; esac
rm -f "$OUTZIP"
SDK=$(realpath $(xcrun --sdk iphoneos --show-sdk-path))
T=$(mktemp -d); D=$T/iPhoneOS.sdk; mkdir -p $D $T/clang
cp -R $RES $T/clang/include
cp $SDK/SDKSettings.json $D/
cp -R $SDK/usr/include $D/usr_include_tmp && mkdir -p $D/usr && mv $D/usr_include_tmp $D/usr/include
# every .tbd stub (small text files) keeps linking resolvable incl. re-exports
(cd $SDK && find . -name '*.tbd' | tar -cf - -T -) | tar -xf - -C $D
# libSystem.B.tbd is only a re-export list: the component stubs it points at (/usr/lib/system/...) are where
# the symbols actually live, including __isPlatformVersionAtLeast, which Swift's availability helpers call.
# A find for '*.tbd' misses them if that directory is a symlink, so copy it explicitly, following links.
if [ -d "$SDK/usr/lib/system" ]; then
  mkdir -p "$D/usr/lib"
  cp -RL "$SDK/usr/lib/system" "$D/usr/lib/" 2>/dev/null || cp -R "$SDK/usr/lib/system" "$D/usr/lib/"
  echo "== usr/lib/system copied: $(find "$D/usr/lib/system" -name '*.tbd' | wc -l | tr -d ' ') stub(s)"
else
  echo "== no usr/lib/system in this SDK"
fi
# Which stub declares __isPlatformVersionAtLeast? Print it, so the next device failure of this class is one
# log line away from its cause. `|| true` on every search: under pipefail a grep that finds nothing fails the
# pipeline, and a diagnostic must never fail the build.
echo "== SDK usr/lib entries: $(ls "$SDK/usr/lib" 2>/dev/null | head -12 | tr '\n' ' ')"
SYMDECL=$( { grep -rl --include='*.tbd' '__isPlatformVersionAtLeast' "$SDK/usr/lib" 2>/dev/null || true; } | head -5)
echo "== __isPlatformVersionAtLeast declared under SDK usr/lib: ${SYMDECL:-<none>}"
SYMPLAT=$( { find "$SDK" -name 'libsystem_platform*' 2>/dev/null || true; } | head -5)
echo "== libsystem_platform in the SDK: ${SYMPLAT:-<none>}"
# Search the whole SDK, not just usr/lib: the declaring stub may live in a framework or a Swift overlay.
SYMALL=$( { grep -rl --include='*.tbd' '__isPlatformVersionAtLeast' "$SDK" 2>/dev/null || true; } | head -5)
echo "== __isPlatformVersionAtLeast anywhere in the SDK: ${SYMALL:-<none>}"
echo "== usr/lib/system-ish entries: $( { ls -d "$SDK"/usr/lib/*system* "$SDK"/usr/lib/*System* 2>/dev/null || true; } | head -8 | tr '\n' ' ')"
echo "== libswiftCore declares stdlib_isOSVersionAtLeast: $( { grep -c 'stdlib_isOSVersionAtLeast' "$D/usr/lib/swift/libswiftCore.tbd" 2>/dev/null || true; } )"

SYMSUB=$( { grep -rl --include='*.tbd' '__isPlatformVersionAtLeast' "$D" 2>/dev/null || true; } | head -5)
echo "== in the shipped subset: ${SYMSUB:-<absent>}"
for S in $SDK/System/Library/Frameworks/*.framework; do
  f=$(basename $S)
  [ -d $S/Headers ] || continue
  mkdir -p $D/System/Library/Frameworks/$f
  cp -R $S/Headers $D/System/Library/Frameworks/$f/
done
# A framework the SDK ships without a .tbd (CoreAudioTypes is one: header-only, no library) still gets
# autolinked by Swift, and ld64.lld fails the link with "auto-linked framework not found". Give every
# such framework an empty stub: the link resolves, and if a real symbol were needed the error names it.
NSTUB=0
for F in $D/System/Library/Frameworks/*.framework; do
  [ -d "$F" ] || continue
  b=$(basename "$F" .framework)
  if ! ls "$F"/*.tbd >/dev/null 2>&1; then
    # Some frameworks keep their stub only under System/Cryptexes in the SDK (WebKit, JavaScriptCore,
    # CoreAudioTypes and a few others). The real stub is there and has the symbols, so use it.
    CX="$D/System/Cryptexes/OS/System/Library/Frameworks/$b.framework/$b.tbd"
    if [ -f "$CX" ]; then
      cp "$CX" "$F/$b.tbd"
      echo "cryptex tbd: $b (stub taken from System/Cryptexes)"
      continue
    fi
    cat > "$F/$b.tbd" <<TBD
--- !tapi-tbd
tbd-version:     4
targets:         [ arm64-ios, arm64e-ios ]
install-name:    '/System/Library/Frameworks/$b.framework/$b'
current-version: 1
compatibility-version: 1
exports:
  - targets:     [ arm64-ios, arm64e-ios ]
    symbols:     []
...
TBD
    NSTUB=$((NSTUB+1))
    echo "stub tbd: $b (the SDK has no .tbd for it)"
  fi
done
echo "== $NSTUB empty framework stub(s) written"
# Swift: stdlib + overlay modules and per-framework Modules dirs (swiftmodule/swiftinterface/modulemap)
if [ -d $SDK/usr/lib/swift ]; then mkdir -p $D/usr/lib/swift && cp -R $SDK/usr/lib/swift/. $D/usr/lib/swift/; fi
for S in $SDK/System/Library/Frameworks/*.framework; do
  f=$(basename $S); [ -d $S/Modules ] || continue
  mkdir -p $D/System/Library/Frameworks/$f; cp -R $S/Modules $D/System/Library/Frameworks/$f/
done
# iOS 26 moved several frameworks out of Frameworks: UIKit now imports <UIUtilities/UIDefines.h> from
# System/Library/SubFrameworks, and without those headers a plain `import UIKit` fails with
# "'UIUtilities/UIDefines.h' file not found". Copy headers and modules for both of the other framework roots.
for BASE in System/Library/SubFrameworks System/Library/PrivateFrameworks; do
  for S in $SDK/$BASE/*.framework; do
    [ -d "$S" ] || continue
    f=$(basename $S)
    if [ -d $S/Headers ]; then mkdir -p $D/$BASE/$f; cp -R $S/Headers $D/$BASE/$f/; fi
    if [ -d $S/Modules ]; then mkdir -p $D/$BASE/$f; cp -R $S/Modules $D/$BASE/$f/; fi
  done
done
python3 $(dirname $0)/strip_macros.py "$D" 2>&1 | tee $T/strip.log | tail -25
# Apple's own prebuilt binary modules, if the SDK has any, would be counted as ours and would mask a
# failed emit. Remove them so "modules installed: N" means what it says.
NPRE=$(find "$D" -name '*-apple-ios.swiftmodule' -type f | wc -l | tr -d ' ')
find "$D" -name '*-apple-ios.swiftmodule' -type f -delete
echo "== removed $NPRE pre-existing binary module(s) from the SDK subset"
# pipefail is on, so a nonzero strip_macros.py fails the build instead of shipping an unpatched SDK.
# swift resource dir: shims + clang builtin headers (frontend -resource-dir)
TC=$(dirname $(xcrun --find swift-frontend))/..
# No stub in the SDK declares __isPlatformVersionAtLeast (the diagnostic lines above prove it), yet Swift's
# inlinable availability helper calls it. clang adds compiler-rt to every device link implicitly and that is
# where the function lives, so ship the archive and prove it carries the symbol before relying on it.
CRDIR=$( { ls -d "$TC"/lib/clang/*/lib/darwin 2>/dev/null || true; } | head -1)
if [ -n "$CRDIR" ] && [ -f "$CRDIR/libclang_rt.ios.a" ]; then
  mkdir -p "$D/clang/lib/darwin"
  cp "$CRDIR/libclang_rt.ios.a" "$D/clang/lib/darwin/"
  echo "== compiler-rt: libclang_rt.ios.a $(du -h "$D/clang/lib/darwin/libclang_rt.ios.a" | cut -f1) copied from $CRDIR"
  echo "== compiler-rt defines __isPlatformVersionAtLeast: $( { nm -gU "$D/clang/lib/darwin/libclang_rt.ios.a" 2>/dev/null || true; } | grep -c '__isPlatformVersionAtLeast')"
else
  echo "== no libclang_rt.ios.a under $TC/lib/clang/*/lib/darwin"
fi
mkdir -p $T/swiftres/clang
echo "TC=$TC"; ls $TC/lib/swift | head -30
SH=$(find $TC/lib/swift $TC/lib -maxdepth 3 -name shims -type d 2>/dev/null | head -1); echo "SH=${SH:-<none>}"
if [ -n "$SH" ]; then
  cp -RL "$SH" $T/swiftres/shims || { echo "FATAL shims copy failed from $SH"; exit 1; }
else
  # Xcode 16.4's toolchain has no lib/swift/shims at all (its lib/swift holds per-platform dirs). Every
  # sdk.zip up to and including v0.7.11 shipped without one and Swift compiled on the device, so absence
  # is not an error; a failed copy of a directory that does exist is.
  echo "note: this toolchain has no shims directory; the SDK's own module maps are used"
fi
cp -RL "$RES" $T/swiftres/clang/include
# A missing shims dir or stdarg.h ships an SDK where every on-device Swift compile fails.
if [ -n "$SH" ] && { [ ! -d $T/swiftres/shims ] || [ -z "$(ls -A $T/swiftres/shims 2>/dev/null)" ]; }; then echo "FATAL swiftres/shims is empty"; exit 1; fi
if [ ! -f $T/swiftres/clang/include/stdarg.h ]; then echo "FATAL clang builtin headers are incomplete"; exit 1; fi
# The host frontend cannot emit a single SDK module without a Swift standard library for the target, and the
# frontend build only makes one when it is asked to (STDLIB=1). Run 53003204262 shipped a frontend with no
# stdlib and built 0 of 414. This puts the shipped modules where -resource-dir looks for them, and proves they
# are there - by count, by name and by the revision they record - before the first interface is attempted.
if [ -n "${SWIFT_STDLIB_DIR:-}" ]; then
  if [ ! -d "$SWIFT_STDLIB_DIR" ]; then echo "FATAL SWIFT_STDLIB_DIR=$SWIFT_STDLIB_DIR is not a directory"; exit 1; fi
  cp -R "$SWIFT_STDLIB_DIR"/. "$T/swiftres/" || { echo "FATAL could not copy the stdlib from $SWIFT_STDLIB_DIR"; exit 1; }
  NSM=$(find "$T/swiftres/lib/swift/iphoneos" -name '*.swiftmodule' -type d 2>/dev/null | wc -l | tr -d ' ')
  echo "STDLIB_IN_RESOURCE_DIR=$NSM"
  ls -la "$T/swiftres/lib/swift/iphoneos" 2>/dev/null | head -10
  SM=$(find "$T/swiftres/lib/swift/iphoneos" -name 'arm64-apple-ios.swiftmodule' -type f 2>/dev/null | head -1)
  if [ -n "$SM" ] && [ -f "$SM" ]; then
    echo "STDLIB_REVISION=$(strings -a "$SM" | grep -m1 -E '^swift-[0-9][^ ]*-RELEASE$' || echo '<none>')"
  else
    echo "STDLIB_REVISION=<no arm64-apple-ios.swiftmodule>"
  fi
  if [ "$NSM" -eq 0 ]; then echo "FATAL SWIFT_STDLIB_DIR was given but no .swiftmodule landed under $T/swiftres/lib/swift/iphoneos"; exit 1; fi
  if [ -z "$SM" ]; then echo "FATAL the stdlib has no arm64-apple-ios.swiftmodule file; every interface needs the standard library"; exit 1; fi
else
  echo "STDLIB_IN_RESOURCE_DIR=0 (no SWIFT_STDLIB_DIR: this frontend has no iOS stdlib to load)"
fi
ls $T/swiftres $T/swiftres/clang | head
# Binary Swift modules from the patched interfaces, so the phone deserializes instead of building them.
if [ "$HOSTFRONT" = "xcode" ]; then HOSTFRONT=$(xcrun -f swift-frontend); fi
if [ -n "$HOSTFRONT" ]; then
  # -x alone passes for a directory, and a directory in this slot is how a modules tree once became
  # the "frontend". Require a regular file that is executable.
  if [ ! -f "$HOSTFRONT" ] || [ ! -x "$HOSTFRONT" ]; then
    echo "FATAL host frontend '$HOSTFRONT' is not an executable file"; exit 1
  fi
  echo "== emitting binary Swift modules (host frontend: $HOSTFRONT)"
  if ! bash $(dirname $0)/build_modules.sh "$HOSTFRONT" "$D" "$T/swiftres"; then
    echo "FATAL module emission failed"; exit 1
  fi
  NMOD=$(find "$D" -name '*-apple-ios.swiftmodule' | wc -l | tr -d ' ')
  if [ "$NMOD" -eq 0 ]; then echo "FATAL modules were requested but none were installed"; exit 1; fi
  echo "== modules installed: $NMOD"
else
  echo "== no host frontend given: sdk.zip ships interfaces only"
fi
if [ -n "$PREMODS" ] && [ -d "$PREMODS" ]; then
  # The artifact is uploaded with its prefix preserved, so it arrives as <dir>/swmods/iPhoneOS.sdk/...
  # Taking PREMODS as an SDK root nested every module under iPhoneOS.sdk/swmods/iPhoneOS.sdk, where
  # nothing reads them, and N counted them as installed.
  if [ -d "$PREMODS/swmods/iPhoneOS.sdk" ]; then PREMODS="$PREMODS/swmods/iPhoneOS.sdk"
  elif [ -d "$PREMODS/iPhoneOS.sdk" ]; then PREMODS="$PREMODS/iPhoneOS.sdk"
  else echo "FATAL prebuilt modules dir $PREMODS is neither an SDK root nor a swmods artifact"; exit 1; fi
  echo "== installing prebuilt modules from $PREMODS"
  N=0
  while IFS= read -r M; do
    if [ -z "$M" ]; then continue; fi
    REL=${M#$PREMODS/}
    mkdir -p "$D/$(dirname "$REL")"
    if cp "$M" "$D/$REL"; then N=$((N+1)); fi
  done <<< "$(find "$PREMODS" -name '*-apple-ios.swiftmodule')"
  echo "prebuilt modules installed: $N"
  if [ "$N" -eq 0 ]; then echo "FATAL prebuilt modules were requested from $PREMODS but none were found"; exit 1; fi
fi
du -sh $T/swiftres
du -sh $D/usr/lib/swift 2>/dev/null; du -sh $D/System/Library/Frameworks/*/Modules 2>/dev/null | sort -h | tail -8
du -sh $D $T/clang
(cd $T && zip -qry -X "$OUTZIP" iPhoneOS.sdk clang swiftres)
unzip -tq "$OUTZIP" > /dev/null || { echo "FATAL sdk.zip failed its integrity check"; exit 1; }
# The subset that shipped for two days held 16.4 interfaces beside Apple's 6.2.4 modules: every compile judged
# the module out of date, rebuilt the interface, and the 6.2.4 compiler refused the SDK by name. Two sources
# went in and nothing compared them, so the comparison is now part of generation, not of a probe.
echo "== stamp consistency: every interface against the binary module beside it"
if ! python3 $(dirname $0)/sdk_stamp_check.py "$OUTZIP" "${SWIFT_EXPECT:-}"; then
  echo "FATAL the subset mixes compilers: an interface stamp differs from the module beside it"; exit 1
fi
ls -la "$OUTZIP"
