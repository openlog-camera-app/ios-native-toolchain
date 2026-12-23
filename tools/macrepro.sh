#!/bin/bash
# Does swift-log's Logging target, compiled the way the app compiles it, die on a Mac the way it dies on the
# device? On device the process died with SIGTRAP inside Sema while synthesizing a caller-side default argument.
# A Mac can tell us whether that is the code, the flags or the device, and it prints the compiler's own stderr,
# which on an assertions-enabled build names the file and line it gave up at.
#
# usage: macrepro.sh <sdk.zip> <swfront-mac.zip or a dir holding bin/swift-frontend> <outdir> [package-ref]
set -uo pipefail
. "$(cd "$(dirname "$0")" && pwd)/ci_env.sh"
ci_header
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
# A refused ulimit used to leave the run at 8 MB without saying so, which made "8 MB and 64 MB both die"
# meaningless. macOS refuses 65536 KB (this image's hard limit is 65520), so ask for the applied limit and
# prove it applied. MAX_KB is what the kernel will actually grant.
MAX_KB=$(max_stack_kb)
echo "== whole target: default stack, then the largest the machine allows ($MAX_KB KB)"
echo "soft $(ulimit -s) KB, hard $(ulimit -Hs) KB"
for kb in 8192 "$MAX_KB"; do
  cache=$PWD/cache-$kb; rm -rf "$cache"; mkdir -p "$cache"
  ( applied=$(ask_stack_kb "$kb") || exit 99
    echo "stack: asked $kb KB, applied $applied KB" > "stack-$kb.txt"
    "$FRONT" -emit-module "${FLAGS[@]}" -module-cache-path "$cache" \
      -emit-module-path "mods/Logging-$kb.swiftmodule" $(find "$SRC" -name '*.swift') ) \
    > "whole-$kb.log" 2>&1
  rc=$?
  echo "whole kb=$kb $(cat "stack-$kb.txt" 2>/dev/null) rc=$rc $(grep -a -m1 -E 'error:|Assertion|UNREACHABLE|Stack dump|STACK LIMIT REFUSED' "whole-$kb.log" | cut -c1-200)" | tee -a whole.txt
done

echo "== whole target with prefer-interface: can an interface (where #isolation is rewritten) replace the binary module"
cache=$PWD/cache-pi; rm -rf "$cache"; mkdir -p "$cache"
( ask_stack_kb "$(max_stack_kb)" >/dev/null || exit 99
  "$FRONT" -emit-module "${FLAGS[@]}" -module-load-mode prefer-interface -module-cache-path "$cache" \
    -emit-module-path mods/Logging-pi.swiftmodule $(find "$SRC" -name '*.swift') ) > whole-prefer-interface.log 2>&1
echo "whole prefer-interface rc=$?" | tee -a whole.txt

echo "== whole target with the binmods directory moved away entirely"
if [ -d "$SDK/binmods" ]; then
  mv "$SDK/binmods" "$SDK/binmods-off"
  cache=$PWD/cache-nb; rm -rf "$cache"; mkdir -p "$cache"
  ( ask_stack_kb "$(max_stack_kb)" >/dev/null || exit 99
    "$FRONT" -emit-module "${FLAGS[@]}" -module-cache-path "$cache" \
      -emit-module-path mods/Logging-nb.swiftmodule $(find "$SRC" -name '*.swift') ) > whole-nobinmods.log 2>&1
  echo "whole no-binmods rc=$?" | tee -a whole.txt
  mv "$SDK/binmods-off" "$SDK/binmods"
else
  echo "no binmods directory to move" | tee -a whole.txt
fi

echo "== whole target with -dump-ast at 64 MB: the last declaration printed names the function it was in"
cache=$PWD/cache-ast; rm -rf "$cache"; mkdir -p "$cache"
( ask_stack_kb "$(max_stack_kb)" >/dev/null || exit 99
  "$FRONT" -dump-ast "${FLAGS[@]}" -module-cache-path "$cache" $(find "$SRC" -name '*.swift') ) > ast.log 2>&1
echo "dump-ast rc=$?" | tee -a whole.txt
tail -40 ast.log > ast-tail.txt
cat ast-tail.txt

echo "== whole target, typecheck only, 64 MB (no codegen, no module emission)"
cache=$PWD/cache-tc; rm -rf "$cache"; mkdir -p "$cache"
( ask_stack_kb "$(max_stack_kb)" >/dev/null || exit 99
  "$FRONT" -typecheck "${FLAGS[@]}" -module-cache-path "$cache" $(find "$SRC" -name '*.swift') ) > typecheck.log 2>&1
echo "typecheck rc=$?" | tee -a whole.txt

echo "== per file, 64 MB (the way the app compiles a package: one file per call)"
cache=$PWD/cache-per; rm -rf "$cache"; mkdir -p "$cache"
for f in $(find "$SRC" -name '*.swift' | sort); do
  b=$(basename "$f")
  ( ask_stack_kb "$(max_stack_kb)" >/dev/null || exit 99
    "$FRONT" -emit-module "${FLAGS[@]}" -module-cache-path "$cache" \
      -emit-module-path "mods/one-$b.swiftmodule" "$f" ) > "per-$b.log" 2>&1
  rc=$?
  # 128+n is the signal: 133 SIGTRAP, 134 SIGABRT, 139 SIGSEGV, 137 SIGKILL
  line=$(grep -a -m1 -E 'Assertion failed|UNREACHABLE|Stack dump|error:' "per-$b.log" | cut -c1-200)
  echo "$b rc=$rc $line" | tee -a perfile.txt
done


echo "== the same compile through Apple's frontend, for comparison"
APPLE=""
for d in /Applications/Xcode*.app; do
  [ -x "$d/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend" ] && APPLE="$d/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend"
done
if [ -n "$APPLE" ]; then
  echo "apple frontend: $APPLE"
  "$APPLE" --version 2>&1 | head -2
  ( ask_stack_kb "$(max_stack_kb)" >/dev/null || exit 99
    "$APPLE" -emit-module "${FLAGS[@]}" -module-cache-path "$PWD/cache-apple" \
      -emit-module-path "mods/Logging-apple.swiftmodule" $(find "$SRC" -name '*.swift') ) > whole-apple.log 2>&1
  echo "whole apple rc=$? $(grep -a -m1 -E 'error:|Assertion|UNREACHABLE|Stack dump' whole-apple.log | cut -c1-200)" | tee -a whole.txt
  echo "== module inputs, both frontends" > modules.txt
  { echo "our sdk: $SDK"; echo "resource dir: $RES"; echo "binmods count: $(ls "$SDK/binmods" 2>/dev/null | wc -l)";
    echo "usr/lib/swift modules: $(find "$RES" -maxdepth 2 -name '*.swiftmodule' | wc -l)";
    echo "our frontend: $("$FRONT" --version 2>&1 | head -1)"; echo "apple frontend: $("$APPLE" --version 2>&1 | head -1)"; } | tee -a modules.txt
else
  echo "no Apple frontend on this image" | tee -a whole.txt
fi

echo "== minimisation: a do/catch with try await calling a function with a caller-side default"
mkdir -p mini
cat > mini/case1.swift <<'SW'
func work() async throws {}
func caller(file: String = #fileID, fn: String = #function, line: UInt = #line) {}
func test() async throws {
    do {
        try await work()
        caller()
    } catch {
    }
}
SW
cat > mini/case2.swift <<'SW'
func work2() async throws {}
func caller2(file: String = #fileID, fn: String = #function, line: UInt = #line) {}
func test2() async throws {
    do {
        try await work2()
        caller2(file: "f", fn: "g", line: 1)
    } catch {
    }
}
SW
cat > mini/case3.swift <<'SW'
func work3() async throws {}
func caller3(file: String = #fileID, fn: String = #function, line: UInt = #line) {}
func test3() async throws {
    try await work3()
    caller3()
}
SW
cat > mini/case4.swift <<'SW'
func work4() async throws {}
func caller4(isolation: isolated (any Actor)? = #isolation) {}
func test4() async throws {
    do {
        try await work4()
        caller4()
    } catch {
    }
}
SW
: > mini.txt
for f in mini/case*.swift; do
  b=$(basename "$f")
  ( ask_stack_kb "$(max_stack_kb)" >/dev/null || exit 99
    "$FRONT" -emit-module "${FLAGS[@]}" -module-cache-path "$PWD/cache-mini" \
      -emit-module-path "mods/$b.swiftmodule" "$f" ) > "mini-$b.log" 2>&1
  rc=$?
  echo "$b rc=$rc $(grep -a -m1 -E 'error:|Assertion|UNREACHABLE|Stack dump' "mini-$b.log" | cut -c1-200)" | tee -a mini.txt
done
echo "MINI_DONE"

echo "== bisect Logger.swift: the full file in both modes, then prefixes every 50 lines with -emit-module"
L=$SRC/Logger.swift
if [ -f "$L" ]; then
  LINES=$(wc -l < "$L" | tr -d ' ')
  echo "Logger.swift has $LINES lines"
  mkdir -p bisect
  : > bisect.txt
  cache=$PWD/cache-b; rm -rf "$cache"; mkdir -p "$cache"
  # Baseline: the whole file on its own, in both modes. The first pass at this only tested prefixes that all
  # stopped short of the end of the file, so it proved nothing about the file itself.
  ( ask_stack_kb "$(max_stack_kb)" >/dev/null || exit 99
    "$FRONT" -typecheck "${FLAGS[@]}" -module-cache-path "$cache" "$L" ) > bisect/full-typecheck.log 2>&1
  echo "full -typecheck rc=$?" >> bisect.txt
  ( ask_stack_kb "$(max_stack_kb)" >/dev/null || exit 99
    "$FRONT" -emit-module "${FLAGS[@]}" -module-cache-path "$cache" -emit-module-path mods/Logger-alone.swiftmodule "$L" ) > bisect/full-emitmodule.log 2>&1
  echo "full -emit-module rc=$?" >> bisect.txt
  # Prefixes every 50 lines, and the full file at the end.
  for n in $(seq 50 50 "$LINES") "$LINES"; do
    head -n "$n" "$L" > "bisect/L-$n.swift"
    ( ask_stack_kb "$(max_stack_kb)" >/dev/null || exit 99
      "$FRONT" -emit-module "${FLAGS[@]}" -module-cache-path "$cache" -emit-module-path "mods/L-$n.swiftmodule" "bisect/L-$n.swift" ) > "bisect/L-$n.log" 2>&1
    echo "prefix=$n rc=$?" >> bisect.txt
  done
  grep -v "rc=1$" bisect.txt || true
  cat bisect.txt
else
  echo "no Logger.swift" | tee bisect.txt
fi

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
  echo
  echo "## module inputs"; cat modules.txt 2>/dev/null
  echo
  echo "## minimisation"; cat mini.txt
  echo
  echo "## dump-ast tail (last declaration before the crash)"; cat ast-tail.txt 2>/dev/null
  echo
  echo "## typecheck rc"; grep "typecheck rc" whole.txt
  echo
  echo "## Logger.swift prefix bisect"; cat bisect.txt 2>/dev/null
} > repro.txt
cat repro.txt
echo "REPRO_DONE"
