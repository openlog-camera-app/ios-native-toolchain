#!/bin/bash
# Shared helpers for the scripts that run on a hosted macOS machine.
#
# Four things have each cost a build, and every one of them was a GNU/Linux assumption in a script that runs on
# macOS: `sort -V` (does not exist there), an Xcode glob that assumed a naming convention (`Xcode_*.app` matches
# nothing when the app is `Xcode-27.2.app` or `Xcode.app`), `cmd | grep -q` taking SIGPIPE from the producer under
# `set -o pipefail`, and a resource-limit request the kernel quietly lowered (65536 KB stack became 8176 KB).
# They live here once, so a script that sources this file cannot repeat them.
#
# usage:  . "$(cd "$(dirname "$0")" && pwd)/ci_env.sh"

XCODE_ROOT=${XCODE_ROOT:-/Applications}

# The machine, the Xcode and the shell, printed first, so a failure on line two is diagnosable from the log
# alone instead of costing another round trip.
ci_header () {
  echo "== machine"
  sw_vers 2>/dev/null || { uname -a; sed -n '1,2p' /etc/os-release 2>/dev/null; }
  echo "arch: $(uname -m)  cpus: $(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo '?')"
  echo "shell: $BASH_VERSION"
  echo "== xcode"
  local x
  if x=$(pick_xcode "${1:-}"); then
    echo "xcode app: $x"
    DEVELOPER_DIR="$x/Contents/Developer" xcodebuild -version 2>&1 | head -2
    echo "swift-frontend: $(DEVELOPER_DIR="$x/Contents/Developer" xcrun --find swift-frontend 2>/dev/null | head -1)"
  else
    echo "xcode app: none found under $XCODE_ROOT"
  fi
}

# The Xcode to use: the pin when it exists, else the newest Xcode* under $XCODE_ROOT, else whatever
# xcode-select reports. Plain `sort` is enough because these names end in the version, and `sort -V` does not
# exist on macOS. Prints the path and returns 0, or prints nothing and returns 1.
pick_xcode () {
  local pin=${1:-${XCODE_APP:-$XCODE_ROOT/Xcode_16.4.app}} x p
  [ -d "$pin" ] && { printf '%s\n' "$pin"; return 0; }
  # Plain `sort` is not enough: `-` sorts before `.`, so "Xcode-27.2.app" would lose to "Xcode.app". Compare the
  # version in the name instead, with python3, which every macOS image has.
  x=$(ls -d "$XCODE_ROOT"/Xcode*.app 2>/dev/null | python3 -c '
import re, sys
best = None
for line in sys.stdin:
    p = line.strip()
    if not p:
        continue
    m = re.search(r"Xcode[-_.]?(\d+(?:\.\d+)*)", p)
    v = tuple(int(n) for n in m.group(1).split(".")) if m else (0,)
    if best is None or v >= best[0]:
        best = (v, p)
print(best[1] if best else "")')
  if [ -z "$x" ]; then
    p=$(xcode-select -p 2>/dev/null) && x=${p%/Contents/Developer}
  fi
  [ -n "$x" ] && [ -d "$x" ] && { printf '%s\n' "$x"; return 0; }
  return 1
}

# The largest stack this machine will actually grant. macOS refuses 65536 KB on our images (hard limit 65520),
# so a script that asks for 65536 keeps 8176 KB and never learns.
max_stack_kb () {
  local h
  h=$(ulimit -Hs 2>/dev/null) || h=8176
  [ "$h" -ge 65520 ] 2>/dev/null && printf '%s\n' 65520 || printf '%s\n' "$h"
}

# Ask for a stack size and prove it was granted. Prints the applied value; returns 99 and says why when the
# kernel lowered it. Call it inside the subshell that will run the command:
#   ( ask_stack_kb "$(max_stack_kb)" >/dev/null || exit 99; exec "$FRONT" ... )
ask_stack_kb () {
  local want=$1 got
  ulimit -s "$want" 2>/dev/null || true
  got=$(ulimit -s)
  if [ "$got" != "$want" ]; then
    echo "STACK LIMIT REFUSED: asked ${want} KB, kept ${got} KB (hard limit $(ulimit -Hs) KB)" >&2
    return 99
  fi
  printf '%s\n' "$got"
}

# grep without SIGPIPE: the producer is read to the end first, so `set -o pipefail` cannot see a 141 from it.
# Use instead of `cmd | grep -q pattern`.
has_match () {  # has_match <pattern> <command...>
  local pat=$1 out n
  shift
  out=$("$@" 2>/dev/null) || true
  n=$(printf '%s\n' "$out" | grep -c -e "$pat" 2>/dev/null) || true
  [ "${n:-0}" -gt 0 ]
}

# The first line of a command's output, without letting `head` close the pipe under the producer's feet.
first_line () {  # first_line <command...>
  "$@" 2>/dev/null | sed -n '1p'
}

# A hosted build is capped (Codemagic kills at 120 minutes and then shows nothing), so a long ninja gets a budget
# of its own: it stops while the script can still print what finished, upload the log and let the cache save.
# NINJA_BUDGET_SEC=0 keeps the old behaviour.
run_with_deadline () {  # run_with_deadline <budget seconds> <command...>
  local budget=$1 start pid
  shift
  if [ "$budget" -le 0 ]; then "$@"; return $?; fi
  start=$SECONDS
  "$@" & pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if [ $((SECONDS - start)) -ge "$budget" ]; then
      echo "DEADLINE_HIT after $((SECONDS - start))s: stopping pid $pid"
      kill -TERM "$pid" 2>/dev/null; sleep 3; kill -KILL "$pid" 2>/dev/null
      wait "$pid" 2>/dev/null
      return 124
    fi
    sleep 5
  done
  wait "$pid"
}
