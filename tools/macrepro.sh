#!/bin/bash
# Does swift-log's Logging target, compiled the way the app compiles it, die on a Mac the way it dies on the
# device? On device the process died with SIGTRAP inside Sema while synthesizing a caller-side default argument.
# A Mac can tell us whether that is the code, the flags or the device, and it prints the compiler's own stderr,
# which on an assertions-enabled build names the file and line it gave up at.
#
# usage: macrepro.sh <sdk.zip> <swfront-mac.zip or a dir holding bin/swift-frontend> <outdir> [package-ref]
set -uo pipefail
SDKZIP=${1:?sdk.zip}
FRONTSRC=${2:?swfront-mac zip or dir}
OUT=${3:-repro}
REF=${4:-1.18.0}
ROOT=$PWD
rm -rf "$OUT"; mkdir -p "$OUT"; cd "$OUT" || exit 1

echo "== machine"; sw_vers; uname -m

if [ -d "$FRONTSRC" ]; then
  FRONT=$FRONTSRC/bin/swift-frontend
else
  unzip -qo "$FRONTSRC" -d front || { echo "FAIL: cannot unzip $FRONTSRC"; exit 1; }
  FRONT=$(find front -type f -name swift-frontend | head -1)
fi
[ -x "$FRONT" ] || { echo "FAIL: no swift-frontend at $FRONT"; exit 1; }
chmod +x "$FRONT" 2>/dev/null
echo "== frontend: $FRONT"
"$FRONT" --version 2>&1 | head -3

mkdir -p sdkroot && unzip -qo "$SDKZIP" -d sdkroot || { echo "FAIL: cannot unzip $SDKZIP"; exit 1; }
SDK=$(find sdkroot -maxdepth 2 -type d -name 'iPhoneOS*.sdk' | head -1)
[ -n "$SDK" ] || SDK=$(find sdkroot -maxdepth 3 -type d -name binmods | head -1 | xargs -I{} dirname {})
RES=$(find sdkroot -maxdepth 3 -type d -name swiftres | head -1)
[ -n "$RES" ] || RES=$(find sdkroot -maxdepth 4 -type d -name swift -path '*usr/lib*' | head -1 | xargs -I{} dirname {} | xargs -I{} dirname {})
[ -n "$SDK" ] && [ -d "$SDK" ] || { echo "FAIL: no iOS SDK inside $SDKZIP"; ls -la sdkroot | head; exit 1; }
[ -n "$RES" ] && [ -d "$RES" ] || { echo "FAIL: no swift resource dir inside $SDKZIP"; ls -la sdkroot | head; exit 1; }
echo "== sdk: $SDK"
echo "== resource dir: $RES"
ls "$SDK/binmods" 2>/dev/null | head -3

git clone -q --depth 1 --branch "$REF" https://github.com/apple/swift-log.git pkg \
  || { echo "FAIL: cannot clone swift-log $REF"; exit 1; }
SRC=$PWD/pkg/Sources/Logging
[ -d "$SRC" ] || { echo "FAIL: no Sources/Logging in swift-log $REF"; exit 1; }
echo "== swift-log $REF: $(ls "$SRC" | tr '\n' ' ')"

mkdir -p mods
# The same flags PackageBuilder.commonArgs uses for a package target on device.
FLAGS=(-parse-as-library -target arm64-apple-ios15.0 -sdk "$SDK" -resource-dir "$RES"
       -module-name Logging -swift-version 5 -enable-objc-interop
       -runtime-compatibility-version none
       -disable-autolinking-runtime-compatibility-dynamic-replacements
       -disable-autolinking-runtime-compatibility-concurrency
       -package-name swift_log -module-load-mode prefer-serialized
       -I "$PWD/mods" -I "$SDK/binmods"
       -Xcc "-fmodules-cache-path=$PWD/cache" -Xcc -isysroot -Xcc "$SDK"
       -Xcc -resource-dir -Xcc "$RES/clang")

: > perfile.txt
: > whole.txt
echo "== whole target, 8 MB then 64 MB"
for kb in 8192 65536; do
  cache=$PWD/cache-$kb; rm -rf "$cache"; mkdir -p "$cache"
  ( ulimit -s "$kb" 2>/dev/null
    "$FRONT" -emit-module "${FLAGS[@]}" -module-cache-path "$cache" \
      -emit-module-path "mods/Logging-$kb.swiftmodule" $(find "$SRC" -name '*.swift') ) \
    > "whole-$kb.log" 2>&1
  rc=$?
  echo "whole kb=$kb rc=$rc $(grep -a -m1 -E 'error:|Assertion|UNREACHABLE|Stack dump' "whole-$kb.log" | cut -c1-200)" | tee -a whole.txt
done

echo "== per file, 64 MB (the way the app compiles a package: one file per call)"
cache=$PWD/cache-per; rm -rf "$cache"; mkdir -p "$cache"
for f in $(find "$SRC" -name '*.swift' | sort); do
  b=$(basename "$f")
  ( ulimit -s 65536 2>/dev/null
    "$FRONT" -emit-module "${FLAGS[@]}" -module-cache-path "$cache" \
      -emit-module-path "mods/one-$b.swiftmodule" "$f" ) > "per-$b.log" 2>&1
  rc=$?
  # 128+n is the signal: 133 SIGTRAP, 134 SIGABRT, 139 SIGSEGV, 137 SIGKILL
  line=$(grep -a -m1 -E 'Assertion failed|UNREACHABLE|Stack dump|error:' "per-$b.log" | cut -c1-200)
  echo "$b rc=$rc $line" | tee -a perfile.txt
done

echo "== any log mentioning an assertion or an unreachable"
grep -al -E 'Assertion failed|UNREACHABLE executed' *.log 2>/dev/null | while read -r l; do
  echo "--- $l"; grep -a -m3 -E 'Assertion failed|UNREACHABLE executed' "$l" | cut -c1-300
done | tee assertions.txt

{
  echo "# swift-log $REF, Logging target, our frontend, our sdk.zip"
  echo
  echo "## whole target"; cat whole.txt
  echo
  echo "## per file"; cat perfile.txt
  echo
  echo "## assertion / unreachable lines"; cat assertions.txt
} > repro.txt
cat repro.txt
echo "REPRO_DONE"
