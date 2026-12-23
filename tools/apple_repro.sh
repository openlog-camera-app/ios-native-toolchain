#!/bin/bash
# Does Apple's own compiler, with Apple's own SDK, compile swift-log 1.18.0's Logging target on arm64?
# No subset of ours is involved: the point is to separate "our packed subset hands the compiler a bad default
# kind" from "the compiler itself traps", which is the question three hypotheses hang on.
# usage: apple_repro.sh [outdir] [package-ref]
set -uo pipefail
. "$(cd "$(dirname "$0")" && pwd)/ci_env.sh"
OUT=${1:-apple}; REF=${2:-1.18.0}
ROOT=$PWD
rm -rf "$OUT"; mkdir -p "$OUT"; cd "$OUT" || exit 1
ci_header

X=$(pick_xcode) || { echo "FAIL no Xcode under $XCODE_ROOT"; exit 1; }
TC="$X/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr"
FRONT="$TC/bin/swift-frontend"
SDK="$X/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk"
RES="$TC/lib/swift"
echo "xcode: $X"
echo "frontend: $FRONT"; "$FRONT" --version 2>&1 | head -2
echo "sdk: $SDK"; echo "resource dir: $RES"
[ -x "$FRONT" ] || { echo "FAIL no swift-frontend"; exit 1; }
[ -d "$SDK" ] || { echo "FAIL no iPhoneOS.sdk"; exit 1; }

git clone -q --depth 1 --branch "$REF" https://github.com/apple/swift-log.git pkg || { echo "FAIL clone"; exit 1; }
SRC=$PWD/pkg/Sources/Logging
mkdir -p mods
FLAGS=(-parse-as-library -target arm64-apple-ios15.0 -sdk "$SDK" -resource-dir "$RES"
       -module-name Logging -swift-version 5 -enable-objc-interop
       -package-name swift_log -module-load-mode prefer-serialized
       -I "$PWD/mods")
: > apple.txt
echo "== whole target, 64 MB, Apple's frontend and Apple's SDK"
cache=$PWD/cache; rm -rf "$cache"; mkdir -p "$cache"
( ask_stack_kb "$(max_stack_kb)" >/dev/null || exit 99
  "$FRONT" -emit-module "${FLAGS[@]}" -module-cache-path "$cache" \
    -emit-module-path mods/Logging-apple.swiftmodule $(find "$SRC" -name '*.swift') ) > whole-apple.log 2>&1
echo "whole apple-sdk rc=$? $(grep -a -m1 -E 'error:|Assertion|UNREACHABLE|Stack dump' whole-apple.log | cut -c1-200)" | tee -a apple.txt
echo "== Logger.swift alone, 64 MB"
( ask_stack_kb "$(max_stack_kb)" >/dev/null || exit 99
  "$FRONT" -emit-module "${FLAGS[@]}" -module-cache-path "$cache" \
    -emit-module-path mods/Logger-alone.swiftmodule "$SRC/Logger.swift" ) > logger-alone.log 2>&1
echo "Logger.swift alone rc=$? $(grep -a -m1 -E 'error:|Assertion|UNREACHABLE|Stack dump' logger-alone.log | cut -c1-200)" | tee -a apple.txt
echo "== typecheck only"
( ask_stack_kb "$(max_stack_kb)" >/dev/null || exit 99
  "$FRONT" -typecheck "${FLAGS[@]}" -module-cache-path "$cache" $(find "$SRC" -name '*.swift') ) > typecheck.log 2>&1
echo "typecheck rc=$?" | tee -a apple.txt
echo "== which Swift module did it load"; grep -a "source:" whole-apple.log | head -3
cat apple.txt
echo "APPLE_REPRO_DONE"
