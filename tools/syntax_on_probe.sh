#!/bin/bash
# Two probes around the capability theory: our frontend cannot expand macros at all, because it is built with
# SWIFT_BUILD_SWIFT_SYNTAX=OFF ("ASTGen/SwiftParser is not supported" is in the binary). A caller-side default that
# is a macro - #isolation is one - then has no expansion to synthesize, which is the shape of the trap.
#
#   mechanism  feed our EXISTING frontend an interface where that default is already rewritten, placed where the
#              compiler will actually load it, and see whether the crash goes away. Cheap, and it tests the
#              mechanism without building anything.
#   run        put swift-log's Logging target through a given frontend, whole target, typecheck and emit-module.
#
# usage: syntax_on_probe.sh mechanism <sdk.zip> <swfront-mac.zip or dir>
#        syntax_on_probe.sh run       <sdk.zip> <path to swift-frontend> [package-ref]
set -uo pipefail
. "$(cd "$(dirname "$0")" && pwd)/ci_env.sh"
MODE=${1:?mechanism|run}
SDKZIP=${2:?sdk.zip}
shift 2
REF=1.18.0
OUT=$PWD/probe-$MODE
rm -rf "$OUT"; mkdir -p "$OUT"; cd "$OUT" || exit 1
echo "== mode: $MODE"

mkdir -p sdkroot && unzip -qo "$SDKZIP" -d sdkroot || { echo "FAIL: cannot unzip $SDKZIP"; exit 1; }
SDK=$(find sdkroot -maxdepth 2 -type d -name 'iPhoneOS*.sdk' | head -1)
RES=$(find sdkroot -maxdepth 3 -type d -name swiftres | head -1)
[ -n "$SDK" ] && [ -d "$SDK" ] || { echo "FAIL: no iOS SDK in $SDKZIP"; exit 1; }
echo "== sdk: $SDK"
echo "== binmods: $(find "$SDK/binmods" -name '*.swiftmodule' | wc -l | tr -d ' ') modules"
echo "== interfaces on the module path: $(find "$SDK" -name '*.swiftinterface' -not -path '*/ifaces/*' 2>/dev/null | wc -l | tr -d ' ') (the rest are parked under ifaces/)"

git clone -q --depth 1 --branch "$REF" https://github.com/apple/swift-log.git pkg || { echo "FAIL: cannot clone swift-log $REF"; exit 1; }
SRC=$PWD/pkg/Sources/Logging
FILES=$(find "$SRC" -name '*.swift')
mkdir -p mods
BASE=(-parse-as-library -target arm64-apple-ios15.0 -sdk "$SDK" -resource-dir "$RES"
      -module-name Logging -swift-version 5 -enable-objc-interop
      -runtime-compatibility-version none
      -disable-autolinking-runtime-compatibility-dynamic-replacements
      -disable-autolinking-runtime-compatibility-concurrency
      -package-name swift_log
      -I "$PWD/mods" -I "$SDK/binmods"
      -Xcc "-fmodules-cache-path=$PWD/cache" -Xcc -isysroot -Xcc "$SDK"
      -Xcc -resource-dir -Xcc "$RES/clang")

run () {  # run <tag> <frontend> <extra flags...>
  local tag=$1 bin=$2; shift 2
  local cache=$PWD/cache-$tag; rm -rf "$cache"; mkdir -p "$cache"
  local rc
  ( ask_stack_kb 8192 >/dev/null || exit 99
    "$bin" -typecheck "${BASE[@]}" "$@" -module-cache-path "$cache" $FILES ) > "typecheck-$tag.log" 2>&1
  rc=$?
  echo "$tag typecheck rc=$rc $(grep -a -m1 -E 'error:|Assertion|UNREACHABLE|Fatal|not supported' "typecheck-$tag.log" | cut -c1-170)"
  ( ask_stack_kb 8192 >/dev/null || exit 99
    "$bin" -emit-module "${BASE[@]}" "$@" -module-cache-path "$cache" -emit-module-path "mods/Logging-$tag.swiftmodule" $FILES ) > "emit-$tag.log" 2>&1
  rc=$?
  echo "$tag emit-module rc=$rc $(grep -a -m1 -E 'error:|Assertion|UNREACHABLE|Fatal|not supported' "emit-$tag.log" | cut -c1-170)"
}

case "$MODE" in
  mechanism)
    SRC_FRONT=${1:?swfront-mac.zip or dir}; shift
    if [ -d "$SRC_FRONT" ]; then FRONT=$SRC_FRONT/bin/swift-frontend
    else unzip -qo "$SRC_FRONT" -d front || { echo "FAIL: cannot unzip $SRC_FRONT"; exit 1; }; FRONT=$(find front -type f -name swift-frontend | head -1); fi
    chmod +x "$FRONT" 2>/dev/null
    echo "== frontend: $FRONT"; "$FRONT" --version 2>&1 | head -2
    echo "== macro support in this binary: $(strings -a "$FRONT" | grep -c 'ASTGen/SwiftParser is not supported') ASTGen-not-supported string(s), $(strings -a "$FRONT" | grep -c 'swift_ASTGen_') ASTGen symbol(s)"

    echo "== control: binary module, exactly the flags the app uses"
    run control "$FRONT" -module-load-mode prefer-serialized

    # Put the rewritten interfaces back where the compiler will actually choose them. build_subset26.sh moved
    # every *-apple-ios.swiftinterface out of the module directories into ifaces/ precisely so the compiler could
    # not pick them, which is why `prefer-interface` alone changed nothing: there was nothing to prefer. Restoring
    # them all (prefer-interface asks for an interface for every module, not just the one that matters) is the
    # real test of whether the rewritten default removes the crash.
    IFCONC=$(find "$SDK/ifaces" -path '*_Concurrency.swiftmodule*' -name '*-apple-ios.swiftinterface' | head -1)
    echo "== _Concurrency interface in ifaces/: ${IFCONC:-none}"
    [ -n "$IFCONC" ] && echo "== #isolation in it: $(grep -c '#isolation' "$IFCONC")"
    echo "== #isolation across every parked interface: $(grep -rl '#isolation' "$SDK/ifaces" 2>/dev/null | wc -l | tr -d ' ') file(s)"
    restored=0
    while IFS= read -r f; do
      rel=${f#"$SDK/ifaces/"}
      mkdir -p "$SDK/$(dirname "$rel")"
      cp "$f" "$SDK/$rel" && restored=$((restored+1))
    done <<< "$(find "$SDK/ifaces" -name '*-apple-ios.swiftinterface' 2>/dev/null)"
    echo "== interfaces restored beside their modules: $restored"
    echo "== with the rewritten interfaces in place, prefer-interface"
    run iface-beside "$FRONT" -module-load-mode prefer-interface
    ;;

  run)
    FRONT=${1:?path to swift-frontend}; shift || true
    [ -n "${1:-}" ] && { REF=$1; shift; }
    [ -x "$FRONT" ] || { echo "FAIL: no frontend at $FRONT"; exit 1; }
    echo "== frontend: $FRONT"; "$FRONT" --version 2>&1 | head -3
    echo "== macro support: $(strings -a "$FRONT" | grep -c 'ASTGen/SwiftParser is not supported') not-supported string(s), $(strings -a "$FRONT" | grep -c 'swift_ASTGen_') ASTGen symbol(s)"
    run syntax "$FRONT" -module-load-mode prefer-serialized
    ;;

  *) echo "FAIL: unknown mode $MODE"; exit 1 ;;
esac

echo "PROBE_DONE"
