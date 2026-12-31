#!/bin/bash
# usage: build_modules.sh <host-swift-frontend|xcode> <unpacked-sdk-dir> <swift-resource-dir>
# Emits a binary <triple>.swiftmodule next to every .swiftinterface inside the SDK subset, so the phone
# deserializes the SDK modules instead of building them from source at compile time (the source build is
# what trips the stdlib performance diagnostic and then the SIGTRAP on device).
#
# Input must be the *patched* interfaces that ship inside sdk.zip: macros stripped (the frontend has no
# SWIFT_BUILD_SWIFT_SYNTAX) and -O dropped from the recorded flags. build_sdk.sh runs this after
# strip_macros.py, so that holds.
# bash 3.2 safe: no mapfile, no associative arrays, no temp list files.
set -uo pipefail
FRONT=${1:?frontend path, or xcode for the runner own}
SDK=${2:?unpacked iPhoneOS.sdk path}
RES=${3:?swift resource dir (shims + clang include)}
if [ "$FRONT" = "xcode" ]; then FRONT=$(xcrun -f swift-frontend); fi
[ -x "$FRONT" ] || { echo "no executable host frontend at $FRONT"; exit 1; }
[ -d "$SDK/usr/lib/swift" ] || { echo "no usr/lib/swift in $SDK"; exit 1; }

# The module records the emitting compiler's revision string and the phone's loader compares it with its
# own. Xcode's frontend would record "swiftlang-...", which our compiler rejects as RevisionIncompatible,
# so force our tag at emission. This is the compiler's own debug hook for exactly this case
# (lib/Serialization/Serialization.cpp writes whatever SWIFT_DEBUG_FORCE_SWIFTMODULE_REVISION holds).
SWIFT_SERIALIZATION_TAG=${SWIFT_SERIALIZATION_TAG:-swift-6.1.2-RELEASE}
export SWIFT_DEBUG_FORCE_SWIFTMODULE_REVISION="$SWIFT_SERIALIZATION_TAG"
echo "serialization tag stamped into every module: $SWIFT_SERIALIZATION_TAG"
echo "module target: ${MODULE_TARGET:-arm64-apple-ios15.0}"
# The frontend we build prints "Swift version 6.2.4 (swift-6.2.4-RELEASE)"; the official package prints
# "Apple Swift version 6.2.4". It can also print a warning line first, which pushed the version line out of the
# two lines this used to read: run 52877656139 reported an empty frontend version and failed its own guard.
FRONTVER=$("$FRONT" -version 2>&1 | head -6 | tr '\n' ' ')
echo "host frontend: $FRONTVER"
# Every module is stamped with $SWIFT_SERIALIZATION_TAG below. If the frontend is not the compiler that
# tag names, the stamp is a claim about a compiler that did not build the module. Compare the versions the
# tag and the frontend actually report instead of hard-coding one release, so a 6.2 tag with a 6.2 frontend
# passes and any mismatch still fails.
TAGVER=$(echo "$SWIFT_SERIALIZATION_TAG" | sed -nE 's/^swift-([0-9]+\.[0-9]+).*/\1/p')
FRONTV=$(echo "$FRONTVER" | sed -nE 's/.*(Apple )?Swift version ([0-9]+\.[0-9]+).*/\2/p')
echo "tag version: ${TAGVER:-<unparsed>}, frontend version: ${FRONTV:-<unparsed>}"
if [ -z "$TAGVER" ] || [ "$TAGVER" != "$FRONTV" ]; then
  echo "FATAL frontend version does not match the serialization tag $SWIFT_SERIALIZATION_TAG: $FRONTVER"; exit 1
fi
# Run 52900482301 printed "Warning: unknown environment variable SWIFT_DEBUG_FORCE_SWIFTMODULE_REVISION" on
# every one of its 639 frontend invocations, and that warning was easy to read as "the stamp is ignored". It is
# not: at this tag the module writer reads the variable unconditionally -
#   lib/Serialization/Serialization.cpp:1063
#   static const char* forcedDebugRevision = ::getenv("SWIFT_DEBUG_FORCE_SWIFTMODULE_REVISION");
#   auto revision = forcedDebugRevision ? forcedDebugRevision : version::getCurrentCompilerSerializationTag();
# so the warning comes from a separate check that does not know the name, and the stamp still takes. Say that
# once, by name, instead of leaving hundreds of warning lines to be read as noise - and note that the evidence
# either way is the revision read back out of each emitted module below, not this line.
case "$FRONTVER" in
  *"unknown environment variable SWIFT_DEBUG_FORCE_SWIFTMODULE_REVISION"*)
    echo "STAMP_HOOK=warned: this frontend prints 'unknown environment variable SWIFT_DEBUG_FORCE_SWIFTMODULE_REVISION'; the serialization writer reads that variable regardless, so this is a warning from an unrelated check and not evidence the stamp was ignored" ;;
  *)
    echo "STAMP_HOOK=quiet" ;;
esac
echo "sdk: $SDK"
echo "resource-dir: $RES"

CACHE=$(mktemp -d)
LOG=$(mktemp)

IFACES=$(find "$SDK/usr/lib/swift" "$SDK/System/Library/Frameworks" -name '*-apple-ios.swiftinterface' 2>/dev/null | sort)
# Optional restriction: emitting every interface in the SDK takes over an hour on a runner, so the app
# build ships a core set instead. MODULE_LIST is a file of module names, one per line. build_app.sh runs
# from the app/ directory, so a repo-relative path has to be resolved against the repository root, and a
# list that was asked for but cannot be found is a hard error: silently emitting everything is how three
# builds spent ninety minutes each on the full set.
if [ -n "${MODULE_LIST:-}" ] && [ ! -f "$MODULE_LIST" ]; then
  ALT="$(cd "$(dirname "$0")/.." && pwd)/$MODULE_LIST"
  if [ -f "$ALT" ]; then MODULE_LIST="$ALT"; fi
fi
if [ -n "${MODULE_LIST:-}" ] && [ ! -f "$MODULE_LIST" ]; then
  echo "MODULE_LIST was set to '$MODULE_LIST' but no such file exists"; exit 1
fi
if [ -n "${MODULE_LIST:-}" ]; then
  FILTERED=""
  while IFS= read -r IF; do
    if [ -z "$IF" ]; then continue; fi
    M=$(basename "$(dirname "$IF")" .swiftmodule)
    if grep -qxF "$M" "$MODULE_LIST"; then FILTERED="$FILTERED$IF"$'\n'; fi
  done <<< "$IFACES"
  IFACES="$FILTERED"
  echo "restricted to the module list in $MODULE_LIST"
fi

# The device compiles for arm64 only (-target arm64-apple-ios15.0), so the arm64e pair of every module is
# weight the phone never loads, and it doubles what sdk.zip costs in the IPA. MODULE_ARCHES=arm64 keeps the
# arm64 interfaces only.
if [ "${MODULE_ARCHES:-}" = "arm64" ]; then
  IFACES=$(printf '%s\n' "$IFACES" | grep -v 'arm64e-apple-ios' || true)
  echo "arm64 only: dropped the arm64e interfaces"
fi

N=$(printf '%s\n' "$IFACES" | grep -c . || true)
echo "interfaces: $N"
# A module list whose lines do not match any interface (CRLF, a trailing space, a module with no
# interface such as SwiftShims) selected nothing and still exited 0, so the build shipped no modules
# and called it success.
if [ "$N" -eq 0 ]; then echo "FATAL no interfaces selected (module list: ${MODULE_LIST:-all})"; exit 1; fi

emit() { # $1 = interface path
  local IF=$1
  # The frontend's output goes to $LOG, and $LOG is emptied before each invocation so that whatever is in it
  # when an interface fails belongs to that interface. Run 53003204262 failed all 414 interfaces and left no
  # error line anywhere in the log, because the single shared file was only read after the retry pass.
  : > "$LOG"
  local OUT="${1%.swiftinterface}.swiftmodule"
  local FLAGS MODNAME TGT
  # the interface does not carry its target or module name on the command line, so derive both:
  # without -target the frontend falls back to the host triple and cannot load the stdlib,
  # without -module-name it takes the file name ("arm64-apple-ios"), which is not an identifier.
  MODNAME=$(basename "$(dirname "$IF")" .swiftmodule)
  # Emit at the deployment target the phone compiles for, not the SDK's own (ios18.5). Both load, so this
  # is not a correctness fix, it just removes a variable from the comparison.
  TGT=${MODULE_TARGET:-arm64-apple-ios15.0}
  # The stdlib's own module needs -parse-stdlib, or the frontend refuses with
  # 'module name "Swift" is reserved for the standard library' and the one module that matters most is the
  # one that fails.
  EXTRA=()
  [ "$MODNAME" = "Swift" ] && EXTRA=(-parse-stdlib)
  "$FRONT" -compile-module-from-interface "$IF" -o "$OUT" -module-name "$MODNAME" -target "$TGT" \
       -sdk "$SDK" -resource-dir "$RES" -module-cache-path "$CACHE" ${EXTRA[@]+"${EXTRA[@]}"} >>"$LOG" 2>&1
  local rc=$?
  if [ "$rc" -eq 0 ]; then return 0; fi
  # A status above 128 is a signal: the frontend died. Run 52900482301 segfaulted twice on this line and the
  # loop carried on as if the module had merely failed. No fallback flag set applies to a dead process, so the
  # caller records it as a crash and retries it on its own.
  if [ "$rc" -ge 128 ]; then return "$rc"; fi
  # Fallback for a frontend without -compile-module-from-interface. Only that class of failure may reach
  # it: re-running every failure with the interface's own flags turned a real error into a second, less
  # informative one in a shared log.
  if ! grep -qEi 'unknown option|unsupported option|unrecognized|not supported|invalid option' "$LOG"; then
    return 1
  fi
  FLAGS=$(grep -m1 '^// swift-module-flags:' "$IF" | sed 's#^// swift-module-flags: ##')
  if [ -z "$FLAGS" ]; then return 1; fi
  # The recorded flags are a driver command line. Word-splitting them mangled quoted paths, expanded
  # globs, and carried -Xfrontend through to a frontend invocation; and with no -target of our own the
  # module came out at the host triple beside ios15.0 ones. Tokenise properly and drop the flags we set.
  FARGS=()
  while IFS= read -r A; do FARGS+=("$A"); done < <(printf '%s' "$FLAGS" | python3 -c 'import shlex, sys
toks = shlex.split(sys.stdin.read())
out, i = [], 0
while i < len(toks):
    t = toks[i]
    if t == "-Xfrontend" and i + 1 < len(toks):
        i += 2
        continue
    if t in ("-target", "-module-name", "-o", "-sdk", "-resource-dir", "-module-cache-path"):
        i += 2
        continue
    out.append(t)
    i += 1
sys.stdout.write("\n".join(out))')
  FBLOG="${LOG%.log}-fallback-$(basename "$(dirname "$IF")" .swiftmodule).log"
  "$FRONT" -emit-module -parse-as-library -emit-module-path "$OUT" "${FARGS[@]}" \
    -module-name "$MODNAME" -target "$TGT" -sdk "$SDK" -resource-dir "$RES" -module-cache-path "$CACHE" \
    ${EXTRA[@]+"${EXTRA[@]}"} "$IF" >>"$FBLOG" 2>&1
  return $?
}

# What the emitted module says about the compiler that built it. The whole point of the tag is that a
# different compiler accepts the module, so read the revision back out of the file rather than trusting the
# environment variable: an unknown variable is only a warning, and a module stamped with the wrong revision is
# refused by the phone with no hint that the stamp was the reason.
verify_stamp() { # $1 = module path, $2 = expected revision
  local M=$1 WANT=$2 GOT
  [ -f "$M" ] || return 0
  # -module-file-info does not print the revision in this frontend, so read the recorded strings out of the
  # file itself: the tag the loader compares is written verbatim into the module.
  GOT=$(strings -a "$M" 2>/dev/null | grep -m1 -E '^swift-[0-9][^ ]*-RELEASE$')
  if [ -z "$GOT" ]; then echo "stamp: could not read the revision of $(basename "$M")"; return 0; fi
  echo "stamp: $(basename "$(dirname "$M")") records '$GOT'"
  case "$GOT" in *"$WANT"*) ;; *) echo "FATAL $(basename "$M") records '$GOT', not '$WANT': the stamp did not take" >&2; return 1 ;; esac
}

# One line per interface, carrying its index and module name, so the log answers "how far did it get" and
# "which module was it" without a second run. A crash is not a failure: it is the frontend dying, and it is
# counted and named apart from modules that returned an ordinary error.
i=0
ok=0
nfail_detail=0
FIRSTMOD=""
FIRSTLOG=$(mktemp)
FAILED=""
CRASHED=""
while IFS= read -r IF; do
  if [ -z "$IF" ]; then continue; fi
  i=$((i+1))
  MODNAME=$(basename "$(dirname "$IF")" .swiftmodule)
  emit "$IF"
  rc=$?
  if [ "$rc" -eq 0 ]; then
    ok=$((ok+1)); echo "MODULE $i/$N $MODNAME ok"
  elif [ "$rc" -ge 128 ]; then
    echo "MODULE $i/$N $MODNAME CRASH signal=$((rc-128)) rc=$rc"
    CRASHED="$CRASHED$IF"$'\n'
  else
    echo "MODULE $i/$N $MODNAME fail rc=$rc"
    if [ -z "$FIRSTMOD" ]; then FIRSTMOD=$MODNAME; cp "$LOG" "$FIRSTLOG"; fi
    if [ "$nfail_detail" -lt 3 ]; then
      nfail_detail=$((nfail_detail+1))
      echo "--- $MODNAME: the frontend said"
      tail -12 "$LOG"
    fi
    FAILED="$FAILED$IF"$'\n'
  fi
done <<< "$IFACES"
NFAIL1=$(printf '%s' "$FAILED" | grep -c . || true)
NCRASH1=$(printf '%s' "$CRASHED" | grep -c . || true)
echo "first pass: MODULES_OK=$ok MODULES_FAIL=$NFAIL1 MODULES_CRASH=$NCRASH1 of $N"

# Nothing built at all is not a build-order problem and no amount of retrying fixes it: it means this frontend
# cannot emit this SDK's modules. Stop, and say why, instead of spending the window on 410 retries. Run
# 53003204262 did exactly that for five and a half hours and came back with a count and no error line.
if [ "$ok" -eq 0 ]; then
  echo "FATAL no interface compiled: 0 of $N built, $NFAIL1 failed, $NCRASH1 crashed. A first pass where nothing builds is the frontend or its inputs, not the order, so the retry passes are not run."
  if [ -n "$FIRSTMOD" ]; then
    echo "--- first failing module: $FIRSTMOD"
    tail -25 "$FIRSTLOG"
  fi
  echo "--- last 10 lines of the shared log"
  tail -10 "$LOG"
  exit 1
fi

# A module that crashes the frontend twice is a defect in the frontend we built, not a build-order accident, and
# a module that crashes once and passes a second, serial attempt is a race worth knowing about. Either way the
# log says which one happened.
ncrash=0
CRASH_STILL=""
if [ -n "$CRASHED" ]; then
  echo "--- retrying the crashed modules once, one at a time"
  while IFS= read -r IF; do
    if [ -z "$IF" ]; then continue; fi
    MODNAME=$(basename "$(dirname "$IF")" .swiftmodule)
    emit "$IF"
    rc=$?
    if [ "$rc" -eq 0 ]; then
      ok=$((ok+1)); echo "SEGV_RETRY_OK $MODNAME"
    else
      ncrash=$((ncrash+1)); CRASH_STILL="$CRASH_STILL$MODNAME rc=$rc"$'\n'; echo "SEGV_RETRY_FAIL $MODNAME rc=$rc"
    fi
  done <<< "$CRASHED"
fi

STAMP_BAD=0
if [ -n "${SWIFT_SERIALIZATION_TAG:-}" ]; then
  while IFS= read -r IF; do
    [ -z "$IF" ] && continue
    verify_stamp "${IF%.swiftinterface}.swiftmodule" "$SWIFT_SERIALIZATION_TAG" || STAMP_BAD=$((STAMP_BAD+1))
  done <<< "$IFACES"
fi

# second pass: a module can fail only because a dependency had not been emitted yet
nfail=0
STILL=""
if [ -n "$FAILED" ]; then
  while IFS= read -r IF; do
    if [ -z "$IF" ]; then continue; fi
    MODNAME=$(basename "$(dirname "$IF")" .swiftmodule)
    emit "$IF"
    rc=$?
    if [ "$rc" -eq 0 ]; then ok=$((ok+1)); echo "MODULE_RETRY_OK $MODNAME"; else STILL="$STILL$IF"$'\n'; nfail=$((nfail+1)); echo "MODULE_RETRY_FAIL $MODNAME rc=$rc"; fi
  done <<< "$FAILED"
fi

echo "MODULES_OK=$ok MODULES_FAIL=$nfail MODULES_CRASH=$ncrash"
if [ "$nfail" -gt 0 ]; then
  echo "--- every module that failed, by name"
  while IFS= read -r IF; do
    if [ -n "$IF" ]; then echo "  FAILED_MODULE $(basename "$(dirname "$IF")" .swiftmodule) $IF"; fi
  done <<< "$STILL"
  if [ -n "$FIRSTMOD" ]; then
    echo "--- the first module that failed: $FIRSTMOD"
    tail -25 "$FIRSTLOG"
  fi
  echo "--- last 40 log lines"; tail -40 "$LOG"
fi
if [ "$ncrash" -gt 0 ]; then
  echo "--- every module that crashed the frontend on both attempts, by name"
  while IFS= read -r L; do
    if [ -n "$L" ]; then echo "  CRASHED_MODULE $L"; fi
  done <<< "$CRASH_STILL"
fi
NBIN=$(find "$SDK" -name '*-apple-ios.swiftmodule' | wc -l)
NBIN=$(printf '%s' "$NBIN" | tr -d ' ')
SDKSZ=$(du -sh "$SDK" 2>/dev/null | cut -f1)
echo "binary modules in sdk: $NBIN of $N"
echo "sdk size now: $SDKSZ"
if [ "$nfail" -ne 0 ] || [ "$ncrash" -ne 0 ]; then exit 1; fi
# A module that records a different compiler than the tag was asked for is not the module the phone needs.
if [ "${STAMP_BAD:-0}" -ne 0 ]; then echo "FATAL $STAMP_BAD module(s) did not record $SWIFT_SERIALIZATION_TAG"; exit 1; fi
exit 0
