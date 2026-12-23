#!/bin/bash
# macrepro.sh records only the exit code. This runs the same compile and asks the machine where it died: the
# backtrace names the frame instead of leaving it to be inferred from the device log. It also settles two
# things macrepro.sh could not: whether the 64 MB stack limit ever applied, and whether the language mode
# matters.
#
# usage: macrepro_lldb.sh <sdk.zip> <swfront-mac.zip or a dir holding bin/swift-frontend> <outdir> [package-ref]
set -uo pipefail
. "$(cd "$(dirname "$0")" && pwd)/ci_env.sh"
SDKZIP=${1:?sdk.zip}
FRONTSRC=${2:?swfront-mac zip or dir}
OUT=${3:-lldbrepro}
REF=${4:-1.18.0}
rm -rf "$OUT"; mkdir -p "$OUT"; cd "$OUT" || exit 1

ci_header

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
file "$FRONT"

# The trap message an assertions-enabled build prints. If the string is in the binary, a silent death is not an
# llvm_unreachable in this build.
echo "== frontend strings"
echo "unreachable-message-count: $(strings -a "$FRONT" | grep -c 'UNREACHABLE executed')"
strings -a "$FRONT" | grep -i -m3 'caller.side' || echo "no caller-side string in the binary"

mkdir -p sdkroot && unzip -qo "$SDKZIP" -d sdkroot || { echo "FAIL: cannot unzip $SDKZIP"; exit 1; }
SDK=$(find sdkroot -maxdepth 2 -type d -name 'iPhoneOS*.sdk' | head -1)
[ -n "$SDK" ] || SDK=$(find sdkroot -maxdepth 3 -type d -name binmods | head -1 | xargs -I{} dirname {})
RES=$(find sdkroot -maxdepth 3 -type d -name swiftres | head -1)
[ -n "$RES" ] || RES=$(find sdkroot -maxdepth 4 -type d -name swift -path '*usr/lib*' | head -1 | xargs -I{} dirname {} | xargs -I{} dirname {})
[ -n "$SDK" ] && [ -d "$SDK" ] || { echo "FAIL: no iOS SDK inside $SDKZIP"; ls -la sdkroot | head; exit 1; }
[ -n "$RES" ] && [ -d "$RES" ] || { echo "FAIL: no swift resource dir inside $SDKZIP"; exit 1; }
echo "== sdk: $SDK"
echo "== resource dir: $RES"

git clone -q --depth 1 --branch "$REF" https://github.com/apple/swift-log.git pkg \
  || { echo "FAIL: cannot clone swift-log $REF"; exit 1; }
SRC=$PWD/pkg/Sources/Logging
[ -d "$SRC" ] || { echo "FAIL: no Sources/Logging in swift-log $REF"; exit 1; }
echo "== swift-log $REF"

mkdir -p mods
BASE=(-parse-as-library -target arm64-apple-ios15.0 -sdk "$SDK" -resource-dir "$RES"
      -module-name Logging -enable-objc-interop
      -runtime-compatibility-version none
      -disable-autolinking-runtime-compatibility-dynamic-replacements
      -disable-autolinking-runtime-compatibility-concurrency
      -package-name swift_log -module-load-mode prefer-serialized
      -I "$PWD/mods" -I "$SDK/binmods"
      -Xcc "-fmodules-cache-path=$PWD/cache" -Xcc -isysroot -Xcc "$SDK"
      -Xcc -resource-dir -Xcc "$RES/clang")
FILES=$(find "$SRC" -name '*.swift')

: > lldb.txt

# Does the stack limit we ask for actually take? This image reports a hard limit of 65520 KB, so 65532 and
# 65536 are both refused and every earlier "64 MB" run silently kept 8176 KB.
echo "== stack limits" | tee -a lldb.txt
echo "soft now: $(ulimit -s)  hard: $(ulimit -Hs)" | tee -a lldb.txt
for kb in 8192 "$(max_stack_kb)" 65532 65536; do
  got=$( ( ulimit -s "$kb" 2>/dev/null; ulimit -s ) )
  echo "requested $kb KB -> applied $got KB" | tee -a lldb.txt
done

run_plain () {  # run_plain <tag> <kb> <extra flags...>
  local tag=$1 kb=$2; shift 2
  local cache=$PWD/cache-$tag; rm -rf "$cache"; mkdir -p "$cache"
  ( ulimit -s "$kb" 2>/dev/null
    echo "applied-stack-kb=$(ulimit -s)" > "stack-$tag.txt"
    "$FRONT" -emit-module "${BASE[@]}" "$@" -module-cache-path "$cache" \
      -emit-module-path "mods/Logging-$tag.swiftmodule" $FILES ) > "plain-$tag.log" 2>&1
  local rc=$?
  local applied=$(cat "stack-$tag.txt" 2>/dev/null)
  local line=$(grep -a -m1 -E 'error:|Assertion|UNREACHABLE|Stack dump' "plain-$tag.log" | cut -c1-160)
  echo "$tag kb=$kb $applied rc=$rc $line" | tee -a lldb.txt
}

echo "== plain runs" | tee -a lldb.txt
run_plain v5-8mb    8192  -swift-version 5
run_plain v5-64mb   "$(max_stack_kb)" -swift-version 5
run_plain v6-64mb   "$(max_stack_kb)" -swift-version 6

echo "== under lldb: the crashing configuration, backtrace of the faulting thread" | tee -a lldb.txt
cache=$PWD/cache-lldb; rm -rf "$cache"; mkdir -p "$cache"
if command -v lldb >/dev/null; then
  ( ask_stack_kb "$(max_stack_kb)" >/dev/null || exit 99
    lldb -b \
      -o run \
      -o "process status" \
      -o "thread backtrace all" \
      -o "register read pc sp fp lr" \
      -o "frame variable" \
      -o quit \
      -- "$FRONT" -emit-module "${BASE[@]}" -swift-version 5 -module-cache-path "$cache" \
         -emit-module-path mods/Logging-lldb.swiftmodule $FILES ) > lldb.log 2>&1
  echo "lldb rc=$?" | tee -a lldb.txt
  grep -a -n -m1 -E 'stop reason' lldb.log | tee -a lldb.txt
  sed -n '/stop reason/,$p' lldb.log | head -120
else
  echo "no lldb on this image" | tee -a lldb.txt
fi

echo "LLDB_DONE"
