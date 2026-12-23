#!/bin/bash
# Is the crash our build of 6.2.4, or 6.2.4 itself?
#
# Our frontend is 6.2.4 and dies where a same-version build should not, so the question is whether swift.org's own
# 6.2.4 macOS toolchain dies on the same source with the same flags and the same SDK subset. This puts the same
# input through three frontends and prints every variable that differs between them, because the official one is a
# macOS toolchain and cannot be identical to ours.
#
# It also runs a minimised #isolation case, which is the shape the trap names: a function whose parameter default
# is `#isolation`, called from inside a do/catch.
#
# usage: official_front_probe.sh <sdk.zip> <swfront-mac.zip or dir holding bin/swift-frontend> [package-ref]
set -uo pipefail
. "$(cd "$(dirname "$0")" && pwd)/ci_env.sh"
ci_header
SDKZIP=${1:?sdk.zip}
FRONTSRC=${2:?swfront-mac zip or dir}
REF=${3:-1.18.0}
OUT=$PWD/official
rm -rf "$OUT"; mkdir -p "$OUT"; cd "$OUT" || exit 1

PKG_URL=https://download.swift.org/swift-6.2.4-release/xcode/swift-6.2.4-RELEASE/swift-6.2.4-RELEASE-osx.pkg

# ---- the SDK subset, the same one the app ships
mkdir -p sdkroot && unzip -qo "$SDKZIP" -d sdkroot || { echo "FAIL: cannot unzip $SDKZIP"; exit 1; }
SDK=$(find sdkroot -maxdepth 2 -type d -name 'iPhoneOS*.sdk' | head -1)
RES=$(find sdkroot -maxdepth 3 -type d -name swiftres | head -1)
[ -n "$SDK" ] && [ -d "$SDK" ] || { echo "FAIL: no iOS SDK in $SDKZIP"; exit 1; }
[ -n "$RES" ] && [ -d "$RES" ] || { echo "FAIL: no swiftres in $SDKZIP"; exit 1; }
echo "== sdk: $SDK"
echo "== resource dir: $RES"

# ---- our frontend
if [ -d "$FRONTSRC" ]; then OURS=$FRONTSRC/bin/swift-frontend
else unzip -qo "$FRONTSRC" -d front || { echo "FAIL: cannot unzip $FRONTSRC"; exit 1; }; OURS=$(find front -type f -name swift-frontend | head -1); fi
chmod +x "$OURS" 2>/dev/null
[ -x "$OURS" ] || { echo "FAIL: no swift-frontend at $OURS"; exit 1; }

# ---- Apple's 6.4.2, the one that compiles the target cleanly
X=$(pick_xcode) || { echo "FAIL: no Xcode"; exit 1; }
APPLE=$X/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend
[ -x "$APPLE" ] || { echo "FAIL: no Apple swift-frontend under $X"; exit 1; }

# ---- swift.org's own 6.2.4 for macOS
if [ ! -f swift-6.2.4.pkg ]; then
  echo "== downloading the official 6.2.4 toolchain"
  T0=$SECONDS
  curl -fsSL --retry 3 "$PKG_URL" -o swift-6.2.4.pkg || { echo "FAIL: cannot download $PKG_URL"; exit 1; }
  echo "download took $((SECONDS - T0))s, $(ls -l swift-6.2.4.pkg | awk '{print $5}') bytes"
fi
if [ ! -d official-pkg ]; then
  echo "== expanding the pkg"
  pkgutil --expand-full swift-6.2.4.pkg official-pkg || { echo "FAIL: pkgutil cannot expand the pkg"; exit 1; }
fi
# The pkg is 1.7 GB and the expanded tree several more; once the frontend is out we do not need the pkg at all.
[ -d official-pkg ] && rm -f swift-6.2.4.pkg
OFFICIAL=$(find official-pkg -type f -name swift-frontend -path '*/usr/bin/*' 2>/dev/null | head -1)
[ -n "$OFFICIAL" ] || OFFICIAL=$(find official-pkg -type f -name swift-frontend 2>/dev/null | head -1)
[ -n "$OFFICIAL" ] || { echo "FAIL: no swift-frontend inside the official pkg"; find official-pkg -maxdepth 4 -type d | head -20; exit 1; }
chmod +x "$OFFICIAL"
OFFICIAL_RES=$(cd "$(dirname "$OFFICIAL")/../lib/swift" 2>/dev/null && pwd)

echo
echo "== the three frontends, and every variable that differs"
: > frontends.txt
for pair in "ours:$OURS" "apple-6.4.2:$APPLE" "official-6.2.4:$OFFICIAL"; do
  name=${pair%%:*}; bin=${pair#*:}
  ver=$("$bin" --version 2>&1 | head -1)
  arch=$(file -b "$bin" 2>/dev/null | sed -E 's/,.*//')
  sha=$(shasum -a 256 "$bin" 2>/dev/null | awk '{print $1}')
  size=$(ls -l "$bin" | awk '{print $5}')
  asserts=$(strings -a "$bin" 2>/dev/null | grep -c 'UNREACHABLE executed')
  astgen=$(strings -a "$bin" 2>/dev/null | grep -c 'swift_ASTGen_')
  syntax=$(strings -a "$bin" 2>/dev/null | grep -c 'ASTGen/SwiftParser is not supported')
  printf '%s\n  bin: %s\n  version: %s\n  arch: %s\n  size: %s\n  sha256: %s\n  UNREACHABLE-string: %s  swift_ASTGen_-symbols: %s  ASTGen-not-supported-string: %s\n' \
    "$name" "$bin" "$ver" "$arch" "$size" "$sha" "$asserts" "$astgen" "$syntax" | tee -a frontends.txt
done
echo "official resource dir: ${OFFICIAL_RES:-unknown}"

# ---- the package
git clone -q --depth 1 --branch "$REF" https://github.com/apple/swift-log.git pkg || { echo "FAIL: cannot clone swift-log $REF"; exit 1; }
SRC=$PWD/pkg/Sources/Logging
FILES=$(find "$SRC" -name '*.swift')

mkdir -p mods
BASE=(-parse-as-library -target arm64-apple-ios15.0 -sdk "$SDK" -resource-dir "$RES"
      -module-name Logging -swift-version 5 -enable-objc-interop
      -runtime-compatibility-version none
      -disable-autolinking-runtime-compatibility-dynamic-replacements
      -disable-autolinking-runtime-compatibility-concurrency
      -package-name swift_log -module-load-mode prefer-serialized
      -I "$PWD/mods" -I "$SDK/binmods"
      -Xcc "-fmodules-cache-path=$PWD/cache" -Xcc -isysroot -Xcc "$SDK"
      -Xcc -resource-dir -Xcc "$RES/clang")

: > results.txt
run_whole () {  # run_whole <name> <frontend>
  local name=$1 bin=$2 cache=$PWD/cache-$name
  rm -rf "$cache"; mkdir -p "$cache"
  ( ask_stack_kb "$(max_stack_kb)" >/dev/null || exit 99
    "$bin" -emit-module "${BASE[@]}" -module-cache-path "$cache" \
      -emit-module-path "mods/Logging-$name.swiftmodule" $FILES ) > "whole-$name.log" 2>&1
  local rc=$?
  echo "whole-target $name rc=$rc $(grep -a -m1 -E 'error:|Assertion|UNREACHABLE|Stack dump|Fatal' "whole-$name.log" | cut -c1-160)" | tee -a results.txt
}

echo
echo "== the full Logging target, same flags, same subset"
run_whole ours "$OURS"
run_whole apple-6.4.2 "$APPLE"
run_whole official-6.2.4 "$OFFICIAL"

# ---- the minimised case: a parameter whose default is #isolation, called inside a do/catch
mkdir -p mini
cat > mini/case1.swift <<'SW'
public func target<T>(_ body: () async throws -> T,
                      isolation: isolated (any Actor)? = #isolation) async rethrows -> T {
  try await body()
}

public nonisolated(nonsending) func caller<T>(_ body: () async throws -> T) async throws -> T {
  do {
    return try await target(body)
  } catch {
    throw error
  }
}
SW
cat > mini/case2.swift <<'SW'
public func target<T>(_ body: () async throws -> T,
                      isolation: isolated (any Actor)? = #isolation) async rethrows -> T {
  try await body()
}

public func caller<T>(_ body: () async throws -> T) async throws -> T {
  do { return try await target(body) } catch { throw error }
}
SW
cat > mini/case3.swift <<'SW'
public func target<T>(_ body: () async throws -> T,
                      isolation: isolated (any Actor)? = #isolation) async rethrows -> T {
  try await body()
}

public func caller<T>(_ body: () async throws -> T) async throws -> T {
  try await target(body)
}
SW

echo
echo "== the minimised #isolation case through each frontend"
for c in case1 case2 case3; do
  for pair in "ours:$OURS" "apple-6.4.2:$APPLE" "official-6.2.4:$OFFICIAL"; do
    name=${pair%%:*}; bin=${pair#*:}
    cache=$PWD/cache-mini-$c-$name; rm -rf "$cache"; mkdir -p "$cache"
    ( ask_stack_kb "$(max_stack_kb)" >/dev/null || exit 99
      "$bin" -typecheck "${BASE[@]}" -module-cache-path "$cache" "mini/$c.swift" ) > "mini/$c-$name.log" 2>&1
    rc=$?
    echo "mini $c $name rc=$rc $(grep -a -m1 -E 'error:|Assertion|UNREACHABLE|Fatal' "mini/$c-$name.log" | cut -c1-140)" | tee -a results.txt
  done
done

echo
echo "== summary"
cat results.txt
echo
echo "== the CMakeCache of an official build, for the comparison the next step needs"
CACHE=$(find official-pkg -name CMakeCache.txt 2>/dev/null | head -1)
echo "CMakeCache in the official pkg: ${CACHE:-none (a release toolchain ships no build tree)}"
echo "OFFICIAL_PROBE_DONE"
