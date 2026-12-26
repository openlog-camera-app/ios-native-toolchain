#!/bin/bash
# A dry run of the CI path: the plumbing, without a build and without a machine.
#
# Every build lost tonight was lost in the first two lines of a script, to something a real run would have shown
# in a second if it had ever been exercised: `sort -V` missing on macOS, an Xcode glob that matched nothing, a
# `| grep -q` that took SIGPIPE, a stack request the kernel lowered. This script exercises exactly those, plus
# each script's own opening, against a fake Xcode root, so a mistake costs a second instead of a build.
#
# usage: bash tools/ci_dryrun.sh          (exit 0 = the plumbing is sound)
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d 2>/dev/null || echo /tmp/dryrun.$$); mkdir -p "$T"
FAIL=0
say () { printf '%s\n' "$*"; }
ok () { printf 'PASS %s\n' "$*"; }
no () { printf 'FAIL %s\n' "$*"; FAIL=1; }

say "== 1. syntax of every script on the CI path"
for f in ci_env.sh build_app.sh cm_shots.sh macrepro.sh macrepro_lldb.sh apple_repro.sh \
         build_subset26.sh build_sdk.sh swift_llvm_ios.sh swift_front_ios.sh build_llvm.sh modbuild.sh \
         swift_front_mac.sh swift_llvm_mac.sh swiftbin_test.sh; do
  if bash -n "$ROOT/tools/$f" 2>"$T/syn.txt"; then ok "$f parses"; else no "$f does not parse: $(head -2 "$T/syn.txt" | tr '\n' ' ')"; fi
done

say "== 2. nothing on the path assumes a GNU shell"
for f in "$ROOT"/tools/*.sh; do
  case "$f" in *ci_dryrun.sh) continue;; esac
  # Only a real use counts: a line whose command part is a comment is documentation, not a pipeline.
  if grep -nE 'sort -V' "$f" 2>/dev/null | grep -vE '^[0-9]+:[[:space:]]*#' | grep -q .; then
    no "$(basename "$f") still uses sort -V: $(grep -nE 'sort -V' "$f" | grep -vE '^[0-9]+:[[:space:]]*#' | head -1)"
  fi
done
for f in "$ROOT"/tools/*.sh; do
  if grep -nE '\|[[:space:]]*grep[[:space:]]+-[A-Za-z]*q' "$f" >/dev/null 2>&1; then
    case "$(grep -nE '\|[[:space:]]*grep[[:space:]]+-[A-Za-z]*q' "$f" | head -1)" in *'#'*) : ;; *) no "$(basename "$f") pipes into grep -q";; esac
  fi
done
say "   (a comment that mentions sort -V is not a use)"

say "== 3. the Xcode lookup, against the names these images actually use"
XR="$T/Xcode-root"; mkdir -p "$XR"
for app in Xcode.app Xcode-27.2.app; do
  D="$XR/$app/Contents/Developer"
  mkdir -p "$D/usr/bin" "$D/Toolchains/XcodeDefault.xctoolchain/usr/bin"
  printf '#!/bin/sh\necho "Xcode stub 27.2"\necho "Build version STUB"\n' > "$D/usr/bin/xcodebuild"
  printf '#!/bin/sh\ncase "$1" in -p) echo "%s";; --find) echo "%s/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend";; esac\n' "$D" "$D" > "$D/usr/bin/xcrun"
  printf '#!/bin/sh\necho "Apple Swift version stub"\n' > "$D/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend"
  chmod +x "$D/usr/bin/xcodebuild" "$D/usr/bin/xcrun" "$D/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend"
done
. "$ROOT/tools/ci_env.sh"
XCODE_ROOT="$XR" PICK=$(XCODE_ROOT="$XR" bash -c '. "'"$ROOT"'/tools/ci_env.sh"; pick_xcode')
case "$PICK" in
  *Xcode-27.2.app) ok "pick_xcode with no pin chose the newest by version: $PICK" ;;
  *Xcode_16.4.app) no "pick_xcode returned the old pin first: $PICK" ;;
  *) no "pick_xcode chose something unexpected: '${PICK:-empty}'" ;;
esac
PR="$T/Xcode-pin-root"; mkdir -p "$PR/Xcode_16.4.app/Contents/Developer"
PINNED=$(XCODE_ROOT="$PR" bash -c '. "'"$ROOT"'/tools/ci_env.sh"; pick_xcode "$XCODE_ROOT/Xcode_16.4.app"')
case "$PINNED" in *Xcode_16.4.app) ok "pick_xcode honours an explicit pin" ;; *) no "pick_xcode ignored the pin: '$PINNED'" ;; esac
EMPTY=$(XCODE_ROOT="$T/nothing-here" bash -c '. "'"$ROOT"'/tools/ci_env.sh"; pick_xcode || echo NONE')
[ "$EMPTY" = "NONE" ] && ok "pick_xcode fails cleanly with no Xcode" || no "pick_xcode returned '$EMPTY' from an empty root"

say "== 4. the stack request is verified, not assumed"
GOT=$(bash -c '. "'"$ROOT"'/tools/ci_env.sh"; max_stack_kb'); say "   this machine grants at most ${GOT} KB"
OUT=$(bash -c 'ulimit -s 4096 2>/dev/null; ulimit -Hs 4096 2>/dev/null; . "'"$ROOT"'/tools/ci_env.sh"; ask_stack_kb 65536' 2>&1); RC=$?
[ "$RC" = 99 ] && ok "an impossible request returns 99 and says why: $OUT" || no "an impossible request returned $RC, not 99"
OUT=$(bash -c '. "'"$ROOT"'/tools/ci_env.sh"; ask_stack_kb 4096' 2>&1); RC=$?
[ "$RC" = 0 ] && [ "$OUT" = 4096 ] && ok "a possible request reports the applied value" || no "a possible request returned rc=$RC out=$OUT"

say "== 5. no SIGPIPE from a producer that dies early"
bash -c 'set -uo pipefail; . "'"$ROOT"'/tools/ci_env.sh"; if has_match "needle" bash -c "yes needle 2>/dev/null | head -n 100000"; then exit 0; else exit 1; fi' \
  && ok "has_match survives a long producer under pipefail" || no "has_match failed or took SIGPIPE"

say "== 6. each script gets past its own opening against a fake Xcode root"
run_head () {  # run_head <script> <max seconds> [args...]
  local s=$1 secs=$2; shift 2
  local log="$T/$(basename "$s").log"
  ( cd "$ROOT" && XCODE_ROOT="$XR" PATH="$T/bin:$PATH" timeout "$secs" bash "$s" "$@" ) > "$log" 2>&1
  if grep -qE 'xcode selected:|xcode app:|== xcode' "$log"; then
    ok "$(basename "$s") reached the Xcode selection: $(grep -m1 -E 'xcode selected:|xcode app:' "$log")"
  else
    no "$(basename "$s") never got to the Xcode selection; first lines: $(head -3 "$log" | tr '\n' ' ')"
  fi
}
mkdir -p "$T/bin"
for t in sudo brew cmake ninja ccache git curl unzip zip shasum sw_vers xcodegen xcode-select; do printf '#!/bin/sh\necho "DRY %s $*"\nexit 0\n' "$t" > "$T/bin/$t"; chmod +x "$T/bin/$t"; done
run_head tools/swift_llvm_ios.sh 6
run_head tools/build_subset26.sh 6 "$XR/Xcode-27.2.app" "$T/out.zip" 6.4.2
run_head tools/apple_repro.sh 6 "$T/apple"
run_head tools/build_app.sh 6
run_head tools/cm_shots.sh 6
run_head tools/macrepro.sh 6 "$T/nosuch.zip" "$T/nosuch-front" "$T/repro"
run_head tools/macrepro_lldb.sh 6 "$T/nosuch.zip" "$T/nosuch-front" "$T/lldbrepro"

say "== 7. the native-tools linker, against a fake tools tree"
# Two stage-2 windows were lost to this linker: one to a symlinked tool being skipped (-type f), one to a directory
# being linked in place of the binary. The fake tree carries all three shapes, so the test runs in seconds here.
if bash "$ROOT/tools/swift_front_mac.sh" --self-test > "$T/selftest.txt" 2>&1; then
  ok "$(tail -1 "$T/selftest.txt")"
else
  no "the native-tools linker self-test failed: $(tail -3 "$T/selftest.txt" | tr '\n' ' ')"
fi

say ""
if [ "$FAIL" = 0 ]; then say "DRYRUN OK: the plumbing is sound"; else say "DRYRUN FAILED: see the FAIL lines above"; fi
say "logs in $T"
exit "$FAIL"
