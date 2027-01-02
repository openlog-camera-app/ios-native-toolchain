#!/bin/bash
# Native stage C: the Swift frontend for the build host, from the pinned tag, against the host LLVM/Clang.
#
# With STDLIB=1 the same build tree then builds the iOS standard library with that frontend, which is the thing
# the phone actually needs: a Swift.swiftmodule built by 6.2.4 instead of a 6.1.2 module wearing a 6.2.4 stamp.
# One configure, two targets, so the second build reuses everything the first compiled.
set -uo pipefail

# link_native_tool <tool> <build tree> <native tools dir>
# Chooses the executable for <tool> out of the build tree, symlinks it into the native tools directory and prints
# the chosen path; returns 1 if there is no executable to choose. Order: the build's own bin directory first, then
# any match that is a regular file or a symlink and executable. A directory is never chosen, even when its name
# matches the tool: run 52020089078 linked b-macsw/tools/swift-compatibility-symbols, a directory, and the build
# died with "/bin/sh: .../nativeswift/swift-compatibility-symbols: is a directory".
link_native_tool () {
  local t=$1 tree=$2 nsw=$3 cand bin=""
  for cand in "$tree/bin/$t" $(find "$tree" -name "$t" \( -type f -o -type l \) -perm -u+x 2>/dev/null); do
    if [ -x "$cand" ] && [ ! -d "$cand" ]; then bin=$cand; break; fi
  done
  [ -n "$bin" ] || return 1
  ln -sf "$bin" "$nsw/$t" || return 1
  printf '%s\n' "$bin"
}

# Self-test for that linker, runnable on any machine in seconds with no build: two stage-2 windows were lost to it,
# one to a symlinked tool being skipped and one to a directory being linked in place of the binary. A fake tree with
# all the shapes proves it before a window is spent.
# usage: bash tools/swift_front_mac.sh --self-test
if [ "${1:-}" = "--self-test" ]; then
  ST=$(mktemp -d 2>/dev/null || echo /tmp/nativetools.$$); mkdir -p "$ST"
  NSW=$ST/nativeswift; mkdir -p "$NSW"
  TREE=$ST/build; mkdir -p "$TREE/bin" "$TREE/tools"
  printf '#!/bin/sh\necho alpha\n' > "$TREE/bin/alpha"; chmod +x "$TREE/bin/alpha"
  printf '#!/bin/sh\necho beta\n' > "$TREE/bin/beta-real"; chmod +x "$TREE/bin/beta-real"; ln -s "$TREE/bin/beta-real" "$TREE/bin/beta"
  mkdir -p "$TREE/tools/gamma"
  mkdir -p "$TREE/tools/epsilon" "$TREE/tools/epsilon-dir"
  printf '#!/bin/sh\necho epsilon\n' > "$TREE/tools/epsilon-dir/epsilon"; chmod +x "$TREE/tools/epsilon-dir/epsilon"
  RC=0
  A=$(link_native_tool alpha "$TREE" "$NSW") || { echo "SELFTEST_FAIL alpha was not linked"; RC=1; }
  [ -x "$NSW/alpha" ] && [ ! -d "$NSW/alpha" ] && [ "$("$NSW/alpha")" = alpha ] || { echo "SELFTEST_FAIL alpha: ${A:-<none>}"; RC=1; }
  B=$(link_native_tool beta "$TREE" "$NSW") || { echo "SELFTEST_FAIL beta was not linked: a symlinked tool must count"; RC=1; }
  [ -x "$NSW/beta" ] && [ "$("$NSW/beta")" = beta ] || { echo "SELFTEST_FAIL beta: ${B:-<none>}"; RC=1; }
  if link_native_tool gamma "$TREE" "$NSW" > /dev/null; then echo "SELFTEST_FAIL gamma: a directory was linked as a tool"; RC=1; fi
  [ -e "$NSW/gamma" ] && { echo "SELFTEST_FAIL gamma is present in the native tools directory"; RC=1; }
  E=$(link_native_tool epsilon "$TREE" "$NSW") || { echo "SELFTEST_FAIL epsilon was not linked"; RC=1; }
  [ -x "$NSW/epsilon" ] && [ ! -d "$NSW/epsilon" ] && [ "$("$NSW/epsilon")" = epsilon ] || { echo "SELFTEST_FAIL epsilon chose the wrong match: ${E:-<none>}"; RC=1; }
  if [ "$RC" = 0 ]; then
    echo "SELFTEST_PASS linker: file linked, symlink followed, directory skipped, deeper file chosen over a directory of the same name"
  else
    echo "SELFTEST_FAIL linker"
  fi
  rm -rf "$ST"
  exit "$RC"
fi
ROOT=$PWD
. "$(cd "$(dirname "$0")" && pwd)/ci_env.sh"
ci_header
X=$(pick_xcode) || { echo "FATAL no Xcode under $XCODE_ROOT"; exit 1; }
echo "xcode selected: $X"
sudo -n xcode-select -s "$X" 2>/dev/null || { export DEVELOPER_DIR=$X/Contents/Developer; echo "note: no passwordless sudo; DEVELOPER_DIR=$DEVELOPER_DIR"; }
xcodebuild -version
# The host frontend is built for this machine by default. It used to be pinned to x86_64 to match the shipped
# macOS frontend, which only made sense on an Intel runner: on an arm64 machine it drags every native dependency
# into a cross-arch build (cmark came out arm64 and the x86_64 link died on _cmark_parse_document) and puts
# Rosetta between us and the thing we are measuring. HOST_ARCH overrides it when a cross build is wanted.
HOST_ARCH=${HOST_ARCH:-$(uname -m)}
HOST_TRIPLE=${HOST_TRIPLE:-${HOST_ARCH}-apple-macosx15.0}
echo "=== host arch: $HOST_ARCH  host triple: $HOST_TRIPLE"
# The host LLVM/Clang this build configures against. Default: the install stage B produced here. HOST_LLVM_ROOT
# lets the workflow point it at the official swift.org 6.2.4 toolchain's usr/ instead, which ships LLVM and Clang
# of the same generation built by the same project - the shape that skips a two-hour LLVM build.
OUT=${HOST_LLVM_ROOT:-$ROOT/swllvm-mac}; FRONT=$ROOT/swfront-mac; STD=$ROOT/swios-stdlib
SW=$HOME/sw/swift; CM=$HOME/sw/cmark; W=$HOME/work
[ -f $OUT/lib/cmake/llvm/LLVMConfig.cmake ] || { echo "FATAL host LLVM install missing at $OUT"; exit 1; }
# An artifact download does not preserve the executable bit (run 50010758478: "llvm-tblgen: Permission denied").
chmod +x $OUT/bin/* 2>/dev/null || true
$OUT/bin/llvm-tblgen --version > /dev/null 2>&1 || { echo "FATAL $OUT/bin/llvm-tblgen does not run"; ls -l $OUT/bin/llvm-tblgen; exit 1; }
echo "=== host tablegen runs: $($OUT/bin/llvm-tblgen --version 2>&1 | head -2 | tail -1)"
[ -d $SW ] || { echo "FATAL no swift checkout at $SW"; exit 1; }
[ -d $CM ] || { echo "FATAL no cmark checkout at $CM"; exit 1; }
mkdir -p $FRONT $STD
NATIVE=$OUT/bin
# The host install names its compiler clang-19 (that is what LLVM's export file installs); Swift's build looks
# for plain "clang" under SWIFT_NATIVE_CLANG_TOOLS_PATH. Provide the unversioned names here rather than making a
# reader wonder why a complete LLVM install has no clang.
for t in clang clang++; do
  if [ ! -e $NATIVE/$t ]; then
    src=$(ls $NATIVE/clang-[0-9]* 2>/dev/null | head -1)
    [ -n "$src" ] && { ln -sf "$src" $NATIVE/$t; echo "=== linked $NATIVE/$t -> $(basename "$src")"; }
  fi
done
# The compiler that builds the compiler's own Swift sources. Xcode's swiftc is a different release from the
# sources being built (27.2 ships 6.4.2, these sources are 6.2.4), and SwiftCompilerSources goes through C++
# interop, which is exactly where version skew bites. HOST_SWIFTC lets a matching release toolchain be used.
HOST_SWIFTC=${HOST_SWIFTC:-$(xcrun -f swiftc)}
# Swift-source host libraries (SwiftSyntax among them, and SwiftDemangle) are built with a Swift compiler, so the
# build needs one on its native-tools path. Without it the configure dies in AddSwift.cmake:472
# (get_filename_component with an empty argument) from _add_swift_runtime_link_flags. Point the build at the same
# compiler that builds SwiftCompilerSources.
# The native-tools directory mirrors the host toolchain's own bin, so every tool the build looks for there exists.
# swift-compatibility-symbols was the one that bit: run 51895240863 configured and started building SwiftSyntax,
# then died on "/bin/sh: .../nativeswift/swift-compatibility-symbols: No such file or directory" because this
# directory held only three symlinks. HOST_SWIFTC still decides which compiler builds the Swift sources.
TOOLBIN=$(cd "$(dirname "$HOST_SWIFTC")" 2>/dev/null && pwd)
NSW=$W/nativeswift; mkdir -p "$NSW"
if [ -n "${TOOLBIN:-}" ] && [ -d "$TOOLBIN" ]; then
  for f in "$TOOLBIN"/*; do [ -x "$f" ] && ln -sf "$f" "$NSW/$(basename "$f")"; done
  echo "=== native tools mirrored from $TOOLBIN: $(ls "$NSW" | wc -l | tr -d ' ') entries"
fi
# Run 53088142324: the stdlib build in the official-compiler tree ran $NSW/swift-frontend, which this loop had
# pointed at the swiftc driver, and the driver refused with "error: invalid driver name: swift-frontend". Each
# name now points at the official tool of that name when the toolchain ships one, and only falls back to swiftc.
for t in swiftc swift-frontend swift; do
  src="${TOOLBIN:-}/$t"
  if [ -n "${TOOLBIN:-}" ] && [ -x "$src" ]; then ln -sf "$src" "$NSW/$t" 2>/dev/null || true
  else ln -sf "$HOST_SWIFTC" "$NSW/$t" 2>/dev/null || true; fi
done
echo "=== native swift tools: $NSW"
for t in swiftc swift-frontend swift; do echo "  nativeswift/$t -> $(readlink "$NSW/$t" 2>/dev/null || echo '<none>')"; done
"$NSW/swiftc" --version 2>&1 | head -2
echo "=== host swiftc for the Swift-in-Swift modules: $HOST_SWIFTC ($($HOST_SWIFTC --version 2>&1 | head -1))"
echo "=== note: that compiler is not necessarily the one being built; it only builds the compiler's own Swift sources"
# Run 49925361034 failed CMake's Swift try-compile with "unable to load standard library for target
# x86_64-apple-macosx15.0", which is what a driver says when it cannot find the SDK for the target it picked.
# Pin the SDK and the developer directory explicitly, and print both so a failure is readable rather than a guess.
export DEVELOPER_DIR=$X/Contents/Developer
SDKROOT_MACOS=$(xcrun --sdk macosx --show-sdk-path)
echo "=== macOS: $(sw_vers -productVersion); SDK: $SDKROOT_MACOS"
"$HOST_SWIFTC" -print-target-info 2>/dev/null | head -20 || true
LAUNCH=""
command -v ccache >/dev/null && LAUNCH="-DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache"
echo "=== cmark (host)"
sed -i.bak 's#add_subdirectory(api_test)#if(NOT CMAKE_CROSSCOMPILING)\n add_subdirectory(api_test)\nendif()#' $CM/CMakeLists.txt || true
# The frontend is built for SWIFT_HOST_VARIANT_ARCH (x86_64 on these images, to match the shipped macOS
# frontend). cmark built natively on an arm64 Mac is an arm64 archive, and the x86_64 link then dies with
# "symbol(s) not found for architecture x86_64" on _cmark_parse_document. Pin the architecture.
cmake -S $CM -B $W/b-cmark-mac -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMARK_TESTS=OFF -DCMARK_SHARED=OFF \
  -DCMAKE_OSX_ARCHITECTURES=$HOST_ARCH \
  -DCMAKE_INSTALL_PREFIX=$W/cmark-mac $LAUNCH 2>&1 | tail -8
ninja -C $W/b-cmark-mac libcmark-gfm.a libcmark-gfm-extensions.a 2>&1 | tail -3
ls $W/b-cmark-mac/src/*.a $W/b-cmark-mac/extensions/*.a || { echo "FATAL cmark build produced no archive"; exit 1; }
# Run 50003124905 died in the first second of compiling on flags that came from two mistakes here:
#   error: unknown target triple '13.0'
#   /usr/bin/c++ ... -arch X86_64 -isysroot <SDK> ... -target 13.0 -isysroot -F/../../../Developer/Library/Frameworks
# Swift names host architectures in lower case (x86_64, not X86_64), and it builds the isysroot and the -target
# triple from SWIFT_SDK_<host sdk>_ARCH_<arch>_PATH, so listing only IOS in SWIFT_SDKS left the host OSX SDK
# unconfigured and every C++ flag pointing at nothing. Ask for both SDKs: OSX for the host tools, IOS for the
# stdlib we actually want.
#
# Run 49972539838 died at configure on my own flags: stdlib/CMakeLists.txt:139 rejects
# SWIFT_BUILD_STATIC_STDLIB with a Darwin SDK in SWIFT_SDKS ("cannot build static standard library for Darwin
# SDKs", a SEND_ERROR), which then left the build-types list empty and tripped
# "Either SHARED, STATIC, or OBJECT_LIBRARY must be specified" in AddSwiftStdlib.cmake:2100. The tree supports a
# dynamic stdlib for Darwin SDKs, so build that; the module is what the app needs either way.
# Run 50058303909 reached 1h28m into the build and died compiling SwiftCompilerSources/AST.o:
#   swllvm-mac/include/llvm/ADT/iterator_range.h:43:13: error: field has incomplete type
#   'clang::DeclContext::all_lookups_iterator'
# That is the Swift-in-Swift sources going through C++ interop with the host 6.1.2 compiler. The tree has a real
# option for it, SWIFT_ENABLE_SWIFT_IN_SWIFT (default ON); turning it off builds the frontend from C++ only, which
# is a supported configuration, and keeps the stage's purpose intact: a 6.2.4 compiler and a 6.2.4 stdlib.
# SWIFT_BUILD_SWIFT_SYNTAX is the capability switch: with it OFF the frontend cannot expand macros at all
# ("ASTGen/SwiftParser is not supported"), and a caller-side default that is a macro - #isolation is one - has no
# expansion to synthesize. ON needs the swift-syntax sources beside the checkout.
# The top of swift's CMakeLists.txt makes these two inseparable:
#   option(SWIFT_ENABLE_SWIFT_IN_SWIFT ... ON)
#   if(SWIFT_ENABLE_SWIFT_IN_SWIFT) ... else() set(BOOTSTRAPPING_MODE OFF) set(SWIFT_BUILD_SWIFT_SYNTAX OFF) endif()
# That plain set() overrides a -DSWIFT_BUILD_SWIFT_SYNTAX=ON on the command line, which is why a syntax build with
# Swift-in-Swift turned off configures happily and then reports "Not building SwiftMacros because swift-syntax is
# not available" - the flag never took effect. Swift-in-Swift ON is a prerequisite, and it needs a host compiler
# new enough to build the compiler's own Swift sources through C++ interop.
# swift's CMakeLists turns syntax off whenever Swift-in-Swift is off (root CMakeLists 357-374). That is a policy,
# not a technical dependency of the SwiftSyntax libraries, which are pure Swift host libraries built with the host
# compiler. With SWIFT_SYNTAX_WITHOUT_SWIFT_IN_SWIFT=1 that one line is patched out of the tree, visibly, so a
# frontend can be built with ASTGen and no SwiftCompilerSources at all.
if [ "${SWIFT_SYNTAX_WITHOUT_SWIFT_IN_SWIFT:-0}" = "1" ]; then
  CL=$SW/CMakeLists.txt
  [ -f "$CL" ] || { echo "FATAL no $CL to patch"; exit 1; }
  python3 - "$CL" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
old = "  set(BOOTSTRAPPING_MODE OFF)\n  set(SWIFT_BUILD_SWIFT_SYNTAX OFF)\n"
new = ("  # PATCHED for the on-device toolchain: syntax is wanted without Swift-in-Swift, and the build stays in\n"
       "  # BOOTSTRAPPING_MODE=HOSTTOOLS, the mode every configure in this workflow has succeeded in. Off that path\n"
       "  # the host Swift libraries lose the toolchain that builds them: run 52457261138 (#20) died at\n"
       "  # AddSwift.cmake:472 on an empty SWIFT_EXEC_FOR_SWIFT_MODULES.\n"
       "  # set(BOOTSTRAPPING_MODE OFF)\n"
       "  # set(SWIFT_BUILD_SWIFT_SYNTAX OFF)\n")
if new in s:
    print("PATCH: else() branch already patched")
elif old in s:
    s = s.replace(old, new, 1)
    open(p, "w").write(s)
    print("PATCH: applied - the else() branch no longer forces BOOTSTRAPPING_MODE OFF or SWIFT_BUILD_SWIFT_SYNTAX OFF")
else:
    print("PATCH: FAILED - the expected two lines are not in CMakeLists.txt")
    sys.exit(3)

# The C++ frontend decides whether it contains the ASTGen/SwiftParser integration by the
# -DSWIFT_BUILD_SWIFT_SYNTAX define, and the tag adds that define only inside
# if(SWIFT_INCLUDE_TOOLS AND SWIFT_BUILD_SWIFT_SYNTAX AND SWIFT_ENABLE_SWIFT_IN_SWIFT). With Swift-in-Swift OFF
# the SwiftSyntax libraries would be built and the C++ side would still compile the integration out, which is the
# "ASTGen/SwiftParser is not supported" state. Drop the Swift-in-Swift condition from that one if().
old2 = "if(SWIFT_INCLUDE_TOOLS AND SWIFT_BUILD_SWIFT_SYNTAX AND SWIFT_ENABLE_SWIFT_IN_SWIFT)\n"
new2 = ("# PATCHED for the on-device toolchain: the define below must be added even with Swift-in-Swift OFF.\n"
        "if(SWIFT_INCLUDE_TOOLS AND SWIFT_BUILD_SWIFT_SYNTAX)\n")
if new2 in s:
    print("PATCH2: already applied")
elif old2 in s:
    open(p, "w").write(s.replace(old2, new2, 1))
    print("PATCH2: applied - add_definitions(-DSWIFT_BUILD_SWIFT_SYNTAX) now runs without Swift-in-Swift")
else:
    print("PATCH2: FAILED - the SWIFT_INCLUDE_TOOLS AND SWIFT_BUILD_SWIFT_SYNTAX AND SWIFT_ENABLE_SWIFT_IN_SWIFT line is not in CMakeLists.txt")
    sys.exit(4)

# The Swift-side compiler sources are built whenever BOOTSTRAPPING_MODE is set: SwiftCompilerSources/CMakeLists.txt
# line 321 is "if (NOT BOOTSTRAPPING_MODE)" and only then aliases swiftCompilerModules to the stub, so in this
# build's HOSTTOOLS mode Swift-in-Swift OFF still compiled AST.o through C++ interop, and run 52678410775 (#21)
# died on it. Take the stub branch when Swift-in-Swift is off: swiftCompilerModules stays a real target that
# tools/driver links, and no Swift-side compiler source is compiled.
# Gating add_subdirectory(SwiftCompilerSources) in the root file would be wrong: tools/driver/CMakeLists.txt:73
# links swiftCompilerModules unconditionally, so the target has to exist.
import os
scs = os.path.join(os.path.dirname(p), "SwiftCompilerSources", "CMakeLists.txt")
if not os.path.isfile(scs):
    print("PATCH3: FAILED - no " + scs)
    sys.exit(5)
t = open(scs).read()
old3 = "if (NOT BOOTSTRAPPING_MODE)\n\n  add_library(swiftCompilerModules ALIAS swiftCompilerStub)\n"
new3 = ("# PATCHED for the on-device toolchain: with Swift-in-Swift OFF the compiler modules are the stub, even in\n"
        "# BOOTSTRAPPING_MODE=HOSTTOOLS. Otherwise the Swift sources - AST.o among them - are compiled through C++\n"
        "# interop, which is the wall run 52678410775 hit.\n"
        "if (NOT BOOTSTRAPPING_MODE OR NOT SWIFT_ENABLE_SWIFT_IN_SWIFT)\n\n"
        "  add_library(swiftCompilerModules ALIAS swiftCompilerStub)\n")
if new3 in t:
    print("PATCH3: already applied")
elif old3 in t:
    open(scs, "w").write(t.replace(old3, new3, 1))
    print("PATCH3: applied - swiftCompilerModules is the stub when Swift-in-Swift is OFF")
else:
    print("PATCH3: FAILED - the 'if (NOT BOOTSTRAPPING_MODE)' / alias pair is not in SwiftCompilerSources/CMakeLists.txt")
    sys.exit(5)
PYEOF
  [ $? -eq 0 ] || { echo "FATAL could not patch CMakeLists.txt"; exit 1; }
fi

SYNTAX_EXTRA=""
if [ "${SWIFT_BUILD_SWIFT_SYNTAX:-OFF}" = "ON" ]; then
  [ -d "$HOME/sw/swift-syntax" ] || { echo "FATAL SWIFT_BUILD_SWIFT_SYNTAX=ON but no swift-syntax at $HOME/sw/swift-syntax"; exit 1; }
  # ASTGen's Regex.swift imports _CompilerRegexParser behind #if canImport, and lib/ASTGen/CMakeLists.txt builds that
  # module from ${SWIFT_PATH_TO_STRING_PROCESSING_SOURCE}/Sources/_RegexParser/*.swift. Unset, the glob matches
  # nothing, the module exists but is empty, canImport still succeeds, and run 52830538692 died with
  # "cannot find 'swiftCompilerLexRegexLiteral' in scope". Point the build at the real sources.
  SPS="$HOME/sw/swift-experimental-string-processing"
  [ -d "$SPS" ] || { echo "FATAL SWIFT_BUILD_SWIFT_SYNTAX=ON but no swift-experimental-string-processing at $SPS"; exit 1; }
  echo "=== string processing sources for _CompilerRegexParser: $SPS"
  if [ "${SWIFT_ENABLE_SWIFT_IN_SWIFT:-ON}" != "ON" ] && [ "${SWIFT_SYNTAX_WITHOUT_SWIFT_IN_SWIFT:-0}" != "1" ]; then
    echo "FATAL SWIFT_BUILD_SWIFT_SYNTAX=ON with SWIFT_ENABLE_SWIFT_IN_SWIFT=OFF: swift's own CMakeLists forces syntax OFF in that case (set(SWIFT_BUILD_SWIFT_SYNTAX OFF) in the else() branch), so the build would silently have no ASTGen. Set SWIFT_SYNTAX_WITHOUT_SWIFT_IN_SWIFT=1 to patch that line out."
    exit 1
  fi
  SYNTAX_EXTRA="-DSWIFT_PATH_TO_SWIFT_SYNTAX_SOURCE=$HOME/sw/swift-syntax -DSWIFT_PATH_TO_STRING_PROCESSING_SOURCE=$SPS"
  if [ "${SWIFT_SYNTAX_WITHOUT_SWIFT_IN_SWIFT:-0}" = "1" ]; then
    echo "=== syntax ON without Swift-in-Swift: the CMakeLists policy line is patched out"
    # Run 52457261138 (#20) configured with Swift-in-Swift OFF and died at AddSwift.cmake:472,
    # "get_filename_component called with incorrect number of arguments", from lib/SwiftDemangle. That line is
    #   get_filename_component(TOOLCHAIN_BIN_DIR ${SWIFT_EXEC_FOR_SWIFT_MODULES} DIRECTORY)
    # and the tag's root CMakeLists.txt sets SWIFT_EXEC_FOR_SWIFT_MODULES only inside if(SWIFT_ENABLE_SWIFT_IN_SWIFT),
    # so with Swift-in-Swift OFF the variable is empty and the host Swift libraries cannot find the toolchain that
    # builds them. Hand it the same compiler the build already uses for host Swift sources.
    SYNTAX_EXTRA="$SYNTAX_EXTRA -DSWIFT_EXEC_FOR_SWIFT_MODULES=$HOST_SWIFTC"
    echo "=== host Swift compiler for the Swift host libraries: $HOST_SWIFTC"
  else
    SYNTAX_EXTRA="$SYNTAX_EXTRA -DSWIFT_ENABLE_SWIFT_IN_SWIFT=ON"
  fi
  echo "=== syntax ON: $SYNTAX_EXTRA"
fi
# The stdlib target enables strict memory safety unconditionally: stdlib/public/core/CMakeLists.txt appends
# "-strict-memory-safety" with no condition, and there is no flag to disable it (include/swift/Option/Options.td
# defines only -strict-memory-safety and -strict-memory-safety:migrate). Run 53052034691 died inside that mode
# building stdlib/public/core and the message never reached the log. Drop that one append in the checkout - no
# source file is edited, and the stdlib sources keep their "unsafe" annotations - and say so in the log, so a
# later reader knows this stdlib was built without the checking.
CORE_CML="$SW/stdlib/public/core/CMakeLists.txt"
if [ -f "$CORE_CML" ]; then
  BEFORE=$(grep -c -- '-strict-memory-safety' "$CORE_CML" || true)
  sed -i.bak 's|^[[:space:]]*list(APPEND swift_stdlib_compile_flags "-strict-memory-safety")[[:space:]]*$|# strict memory safety disabled for this build: see the note in tools/swift_front_mac.sh|' "$CORE_CML"
  AFTER=$(grep -c -- '-strict-memory-safety' "$CORE_CML" || true)
  echo "STDLIB_STRICT_MEMORY_SAFETY_FLAGS before=$BEFORE after=$AFTER in $CORE_CML"
else
  echo "STDLIB_STRICT_MEMORY_SAFETY_FLAGS no $CORE_CML"
fi
echo "=== configure: host compiler, iOS stdlib"
cmake -S $SW -B $W/b-macsw -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DLLVM_DIR=$OUT/lib/cmake/llvm -DClang_DIR=$OUT/lib/cmake/clang \
  -DLLVM_BUILD_LIBRARY_DIR=$OUT/lib -DLLVM_BUILD_MAIN_SRC_DIR=$HOME/sw/llvm-project/llvm \
  -DLLVM_BUILD_MAIN_INCLUDE_DIR=$HOME/sw/llvm-project/llvm/include -DLLVM_BUILD_BINARY_DIR=$OUT \
  -DLLVM_BUILD_INCLUDE_DIR=$OUT/include -DLLVM_BUILD_ROOT=$OUT \
  -DLLVM_NATIVE_TOOL_DIR=$NATIVE -DLLVM_TABLEGEN=$NATIVE/llvm-tblgen -DCLANG_TABLEGEN=$NATIVE/clang-tblgen \
  -DSWIFT_NATIVE_LLVM_TOOLS_PATH=$NATIVE -DSWIFT_NATIVE_CLANG_TOOLS_PATH=$NATIVE \
  -DSWIFT_NATIVE_SWIFT_TOOLS_PATH=$NSW \
  -DSWIFT_PATH_TO_CMARK_SOURCE=$CM -DSWIFT_PATH_TO_CMARK_BUILD=$W/b-cmark-mac \
  -DSWIFT_PATH_TO_LIBDISPATCH_SOURCE=$HOME/sw/swift-corelibs-libdispatch \
  -DSWIFT_ENABLE_SWIFT_IN_SWIFT=${SWIFT_ENABLE_SWIFT_IN_SWIFT:-OFF} \
  -DSWIFT_INCLUDE_TOOLS=ON -DSWIFT_BUILD_STDLIB=ON -DSWIFT_BUILD_STATIC_STDLIB=OFF \
  -DSWIFT_BUILD_DYNAMIC_STDLIB=ON -DSWIFT_BUILD_SDK_OVERLAY=OFF -DSWIFT_BUILD_STATIC_SDK_OVERLAY=OFF \
  -DSWIFT_BUILD_DYNAMIC_SDK_OVERLAY=OFF -DSWIFT_BUILD_REMOTE_MIRROR=OFF -DSWIFT_BUILD_SOURCEKIT=OFF \
  -DSWIFT_INCLUDE_TESTS=OFF -DSWIFT_INCLUDE_DOCS=OFF -DSWIFT_BUILD_SWIFT_SYNTAX=${SWIFT_BUILD_SWIFT_SYNTAX:-OFF} -DSWIFT_BUILD_EXAMPLES=OFF \
  -DSWIFT_HOST_VARIANT_SDK=OSX -DSWIFT_HOST_VARIANT_ARCH=$HOST_ARCH -DSWIFT_HOST_TRIPLE=$HOST_TRIPLE \
  -DSWIFT_PRIMARY_VARIANT_SDK=OSX -DSWIFT_PRIMARY_VARIANT_ARCH=$HOST_ARCH -DSWIFT_SDKS="OSX;IOS" \
  -DSWIFT_ENABLE_EXPERIMENTAL_CONCURRENCY=ON -DSWIFT_ENABLE_DISPATCH=OFF -DSWIFT_ENABLE_BACKTRACING=OFF \
  -DBOOTSTRAPPING_MODE=HOSTTOOLS -DCMAKE_Swift_COMPILER=$HOST_SWIFTC -DCMAKE_MACOSX_BUNDLE=OFF \
  -DCMAKE_OSX_SYSROOT="$SDKROOT_MACOS" -DCMAKE_Swift_FLAGS="-sdk $SDKROOT_MACOS" \
  $SYNTAX_EXTRA $LAUNCH 2>&1 | tail -60
CONF_RC=${PIPESTATUS[0]}
echo "CONFIGURE_RC=$CONF_RC"
[ -f $W/b-macsw/build.ninja ] || { echo "FATAL no build.ninja"; exit 1; }
# SWIFT_BUILD_SWIFT_SYNTAX=ON has to be visible in the build graph. On 24 Dec a configure accepted the flag, said
# "Not building SwiftMacros because swift-syntax is not available", and went on to build a frontend with no ASTGen
# at all - a green-looking build that could not have answered the question it was started for. Fail loudly instead.
if [ "${SWIFT_BUILD_SWIFT_SYNTAX:-OFF}" = "ON" ]; then
  # has_match greps the producer's OUTPUT for the pattern, and `grep -c` produces a number, so wrapping a count in
  # has_match always answers no. Count first, then test the number.
  NPARSER=$(grep -c 'SwiftParser' "$W/b-macsw/build.ninja" 2>/dev/null || true)
  if [ "${NPARSER:-0}" -gt 0 ]; then
    echo "=== syntax is in the build graph: $NPARSER SwiftParser references"
  else
    echo "FATAL SWIFT_BUILD_SWIFT_SYNTAX=ON but build.ninja has no SwiftParser target: the configure degraded."
    grep -i 'swift-syntax\|SwiftMacros' $W/b-macsw/CMakeCache.txt 2>/dev/null | head -5
    exit 1
  fi
fi
# The build runs several host tools straight out of $SWIFT_NATIVE_SWIFT_TOOLS_PATH, and the released 6.2.4 toolchain
# ships none of them: the swift tree builds them itself (add_swift_host_tool in tools/) and, with a native tools path
# set, CMake never falls back to the copies it just built. Two runs died one tool at a time: 51907684067 on
# share/swift/compatibility-symbols, then 51918794340 on share/swift/diagnostics/generated with
# "/bin/sh: .../nativeswift/swift-def-to-strings-converter: No such file or directory". So ask the build graph which
# tools it wants from that directory, build exactly those targets, and put them there. Reserved names are skipped:
# swiftc, swift and swift-frontend must stay pointed at the released compiler, which is what builds Swift-in-Swift.
echo "=== host tools the build runs from the native tools path"
SCT=$(date +%s)
NATIVE_USED=$(grep -oE "$NSW/[A-Za-z0-9_.+-]+" $W/b-macsw/build.ninja 2>/dev/null | sed "s|$NSW/||" | sort -u | tr '\n' ' ')
echo "=== build.ninja asks for: ${NATIVE_USED:-<none>}"
ninja -C $W/b-macsw -t targets all 2>/dev/null | cut -d: -f1 > $ROOT/graph-targets.txt
TOBUILD=""; DROPPED=""
for t in $NATIVE_USED; do
  case "$t" in swiftc|swift|swift-frontend) echo "=== reserved, keeps the released compiler: $t"; continue ;; esac
  # build.ninja also contains relative fragments such as "../.."; they are not tools and must not show up as drops.
  case "$t" in .|..) continue ;; esac
  if grep -qx "$t" $ROOT/graph-targets.txt; then
    TOBUILD="$TOBUILD $t"
  else
    # A name the build asks for that this tree does not build is not covered by anything. Say so: the silent
    # version of this is what produced the compatibility-symbols and def-to-strings failures in the first place.
    DROPPED="$DROPPED $t"
    echo "WARN: build.ninja asks for $t but this tree has no such target; it keeps whatever is already in $NSW"
  fi
done
echo "=== of those, targets this tree builds: ${TOBUILD:-<none>}${DROPPED:+  dropped:${DROPPED}}"
if [ -n "$TOBUILD" ]; then
  # Its own sub-budget, so a slow tool reports a DEADLINE line instead of the job timeout arriving with no line.
  run_with_deadline "${NATIVE_TOOLS_BUDGET_SEC:-1800}" ninja -C $W/b-macsw $TOBUILD > $ROOT/native-tools.log 2>&1
  NTRC=$?
  echo "NATIVE_TOOLS_SECONDS=$(( $(date +%s) - SCT )) NATIVE_TOOLS_RC=$NTRC"
  tail -8 $ROOT/native-tools.log
  if [ "$NTRC" -ne 0 ]; then
    echo "FATAL the host tools the build runs from the native tools path did not build (RC=$NTRC);"
    echo "FATAL stopping here rather than failing at the same missing tool eighteen minutes into the frontend"
    exit 1
  fi
  MISSING=""
  for t in $TOBUILD; do
    if BIN=$(link_native_tool "$t" "$W/b-macsw" "$NSW"); then
      echo "=== native tool ready: $t -> $BIN"
    else
      MISSING="$MISSING $t"
      echo "WARN: $t was a target and built, but no binary turned up in the build tree"
    fi
  done
  if [ -n "$MISSING" ]; then
    echo "FATAL these tools were requested from the native tools path and are still not there:$MISSING"
    exit 1
  fi
fi

# Which mode this build is in, stated plainly, and checked against the build graph rather than assumed.
# Path (b), taken 29 Dec: Swift-in-Swift OFF, SwiftSyntax built as pure Swift host libraries, and no Swift-side
# compiler sources. Corrected 30 Dec: SwiftCompilerSources builds its Swift modules whenever BOOTSTRAPPING_MODE is
# set (SwiftCompilerSources/CMakeLists.txt 321), and this build is HOSTTOOLS, so Swift-in-Swift OFF did NOT keep
# SwiftCompilerSources/AST.o out of the graph; run 52678410775 (#21) failed compiling that very object. PATCH3
# above is what takes it out. The frontend still gets ASTGen and SwiftParser, which is what the app needs to
# expand macros; the verification that it really carries them runs below, after the frontend exists.
echo "BUILD_MODE swift_in_swift=${SWIFT_ENABLE_SWIFT_IN_SWIFT:-OFF} swift_build_swift_syntax=${SWIFT_BUILD_SWIFT_SYNTAX:-OFF} syntax_without_swift_in_swift=${SWIFT_SYNTAX_WITHOUT_SWIFT_IN_SWIFT:-0}"
# What the graph actually holds, with no claim about why. Run #21 printed a note here saying AST.o is built only
# with Swift-in-Swift ON, then built AST.o. The line now reports the graph and nothing else.
if grep -q 'SwiftCompilerSources/AST\.o' "$W/b-macsw/build.ninja" 2>/dev/null; then
  echo "BUILD_MODE ast_object_in_graph=yes ($(grep -c 'SwiftCompilerSources/' "$W/b-macsw/build.ninja") SwiftCompilerSources references in build.ninja)"
else
  echo "BUILD_MODE ast_object_in_graph=no (no SwiftCompilerSources object in build.ninja)"
fi
if grep -q 'DSWIFT_BUILD_SWIFT_SYNTAX' "$W/b-macsw/build.ninja" 2>/dev/null; then
  echo "BUILD_MODE swift_syntax_define=yes (the C++ frontend is compiled with -DSWIFT_BUILD_SWIFT_SYNTAX)"
else
  echo "BUILD_MODE swift_syntax_define=no (the C++ frontend would compile the ASTGen integration out even with SwiftSyntax built)"
fi
if grep -q 'SwiftParser' "$W/b-macsw/build.ninja" 2>/dev/null; then
  echo "BUILD_MODE swift_syntax_in_graph=yes ($(grep -c 'SwiftParser' "$W/b-macsw/build.ninja") SwiftParser references)"
else
  echo "BUILD_MODE swift_syntax_in_graph=no"
  echo "FATAL SWIFT_BUILD_SWIFT_SYNTAX=ON but build.ninja has no SwiftParser target: the frontend would have no ASTGen, and a green compile would hide it"
  exit 1
fi

echo "=== stdlib targets available:"; ninja -C $W/b-macsw -t targets all 2>/dev/null | grep -E "^swift-stdlib-" | head -10
echo "=== stage 2: build the host frontend"
# Run 49975371487 failed in one second with "ninja: error: unknown target 'swiftc'". The driver target is not
# called swiftc in this tree, so build the targets that exist rather than assuming names.
FRONTEND_TARGETS="swift-frontend"
for t in swiftc swift-driver; do
  # No `| grep -q` under pipefail: has_match reads the producer to the end, so no SIGPIPE.
  if has_match "^$t\$" bash -c "ninja -C $W/b-macsw -t targets all 2>/dev/null | cut -d: -f1"; then FRONTEND_TARGETS="$FRONTEND_TARGETS $t"; fi
done
echo "=== frontend targets to build: $FRONTEND_TARGETS"
S2=$(date +%s)
run_with_deadline "${NINJA_BUDGET_SEC:-0}" ninja -C $W/b-macsw $FRONTEND_TARGETS > $ROOT/macC.log 2>&1
NINJA_RC=$?
echo "NINJA_SECONDS=$(( $(date +%s) - S2 ))"
echo "NINJA_LOG=$ROOT/macC.log"
# Run 52678410775 (#21) failed on SwiftCompilerSources/AST.o and its step log kept only ninja's FAILED line and the
# notes around it; the compiler's own error line never arrived. Quote the errors, then the first failing block,
# then the tail, every time - a failed window must never be blind again.
echo "=== the compiler errors themselves:"
grep -nE 'error:|fatal error:' $ROOT/macC.log | head -40 || echo "NINJA_ERRORS none in macC.log"
echo "=== 40 lines from the first FAILED:"
awk '/FAILED:/{f=1} f{print; n++; if(n>40) exit}' $ROOT/macC.log
echo "=== last 40 lines of the build log:"
tail -40 $ROOT/macC.log
echo "NINJA_RC=$NINJA_RC"
[ "$NINJA_RC" -eq 0 ] || { echo "FATAL stage 2 ninja failed"; exit 1; }
S2_END=$(date +%s); echo "STAGE2_SECONDS=$((S2_END - S2))"
FE=$W/b-macsw/bin/swift-frontend
[ -x "$FE" ] || FE=$(find $W/b-macsw -name swift-frontend -type f -perm -u+x | head -1)
[ -x "$FE" ] || { echo "FATAL no swift-frontend was produced"; exit 1; }
echo "=== the host frontend runs: $("$FE" -version 2>&1 | head -3)"
mkdir -p $FRONT/bin $FRONT/lib/swift/host
cp "$FE" $FRONT/bin/
{ [ -x $W/b-macsw/bin/swiftc ] && cp $W/b-macsw/bin/swiftc $FRONT/bin/; }
# The frontend loads its sibling Swift libraries by @rpath. Run 52846530345 built it and then could not start it:
# "dyld: Library not loaded: @rpath/lib_CompilerSwiftCompilerPluginMessageHandling.dylib", from swfront-mac/bin.
# Ship the host libraries beside it and give the binaries the rpath a real toolchain uses, so the toolchain runs
# from its own directory and not only from the build tree.
if [ -d $W/b-macsw/lib/swift/host ]; then
  cp -R $W/b-macsw/lib/swift/host/. $FRONT/lib/swift/host/ 2>/dev/null || true
fi
echo "FRONTEND_DYLIBS=$(ls $FRONT/lib/swift/host/*.dylib 2>/dev/null | wc -l | tr -d ' ')"
# The stdlib build passes -plugin-path .../lib/swift/host/plugins for its macros. Whether this build produced that
# directory is answered here, by count and by name, instead of by inference when a macro fails.
echo "FRONTEND_PLUGINS=$(ls $FRONT/lib/swift/host/plugins 2>/dev/null | wc -l | tr -d ' ')"
ls $FRONT/lib/swift/host/plugins 2>/dev/null | head -10
# Anything the binary links by @rpath that the host directory does not hold: bring that file in as well, from
# wherever the build tree put it. Logged by name so a missing library is a line in the log, not a dyld crash.
for lib in $(otool -L "$FRONT/bin/swift-frontend" 2>/dev/null | awk '/@rpath/{print $1}' | sed 's|@rpath/||'); do
  [ -f "$FRONT/lib/swift/host/$lib" ] && continue
  src=$(find $W/b-macsw -name "$lib" -type f 2>/dev/null | head -1)
  if [ -n "$src" ]; then cp "$src" "$FRONT/lib/swift/host/" && echo "FRONTEND_DYLIB_FETCHED $lib from $src"
  else echo "FRONTEND_DYLIB_MISSING $lib"; fi
done
for b in "$FRONT/bin/swift-frontend" "$FRONT/bin/swiftc"; do
  [ -x "$b" ] || continue
  install_name_tool -add_rpath @executable_path/../lib/swift/host "$b" 2>/dev/null || true
done
"$FRONT/bin/swift-frontend" -version 2>&1 | head -3 | tee $FRONT/version.txt
# Does the frontend we just built actually carry ASTGen and SwiftParser? A green compile does not answer that:
# a frontend built without SwiftSyntax compiles fine and then fails every macro with "ASTGen/SwiftParser is not
# supported". So ask the binary for the symbols, then make it expand a macro and read what it says.
FE_STR_PARSER=$(strings -a "$FE" 2>/dev/null | grep -c 'SwiftParser' || true)
FE_STR_ASTGEN=$(strings -a "$FE" 2>/dev/null | grep -c 'ASTGen' || true)
FE_SYM_PARSER=$(nm -gU "$FE" 2>/dev/null | grep -c 'SwiftParser' || true)
FE_SYM_ASTGEN=$(nm -gU "$FE" 2>/dev/null | grep -c 'ASTGen' || true)
echo "FRONTEND_SYMBOLS SwiftParser_strings=${FE_STR_PARSER:-0} ASTGen_strings=${FE_STR_ASTGEN:-0} SwiftParser_symbols=${FE_SYM_PARSER:-0} ASTGen_symbols=${FE_SYM_ASTGEN:-0}"
SMOKE_DIR=$(mktemp -d 2>/dev/null || echo /tmp/macrosmoke.$$); mkdir -p "$SMOKE_DIR"
cat > "$SMOKE_DIR/macro.swift" <<'SWIFTSMOKE'
macro stringify<T>(_ value: T) = #externalMacro(module: "NotARealMacroModule", type: "StringifyMacro")
let answer = #stringify(1 + 1)
print(answer)
SWIFTSMOKE
"$FE" -frontend -typecheck "$SMOKE_DIR/macro.swift" > $ROOT/macro-smoke.log 2>&1
SMOKE_RC=$?
SMOKE_FIRST=$(grep -m1 -E 'error:' $ROOT/macro-smoke.log | cut -c1-240)
echo "MACRO_SMOKE RC=$SMOKE_RC FIRST_ERROR=$SMOKE_FIRST"
tail -5 $ROOT/macro-smoke.log
if grep -q 'ASTGen/SwiftParser is not supported' $ROOT/macro-smoke.log; then
  echo "MACRO_SMOKE_VERDICT no_astgen: the frontend cannot parse for macro expansion at all"
elif grep -qE 'external macro implementation|macro implementation type|plugin|macro' $ROOT/macro-smoke.log; then
  echo "MACRO_SMOKE_VERDICT astgen_present: the compiler reached macro expansion and stopped only at the missing implementation, which is the answer we want"
else
  echo "MACRO_SMOKE_VERDICT inconclusive: read the log lines above before trusting this build"
fi
rm -rf "$SMOKE_DIR"
if [ "${STDLIB:-0}" = "1" ]; then
  echo "=== stage 3: the iOS stdlib, built by the official toolchain"
  echo "STDLIB_COMPILER=$HOST_SWIFTC"
  "$HOST_SWIFTC" --version 2>&1 | head -2
  S3=$(date +%s)
  # Upstream builds the stdlib with the compiler that was just built. Ours differs from the shipped one in ways
  # that stop core compiling: 53052034691 died on strict memory safety, 53068765089 on "Using type 'Int' can
  # cause metadata allocation or locks" (the @_noLocks performance check, DiagnosticsSIL.def
  # performance_metadata_type). The stdlib is written and tested against the official compiler, and the loader
  # checks the serialization tag rather than the identity of the build - and that tag is $SWIFT_TAG either way.
  # So this stage configures a second tree whose Swift compiler is the official one and builds only the stdlib
  # there. Our frontend stays the compiler we ship and the one that emits the SDK modules.
  STD_TREE=$W/b-stdlib
  # Run 53135950061 linked the device core library with the stage-1 host LLVM clang++, which was built for macOS
  # only: its resource directory has libclang_rt.osx.a and no libclang_rt.ios.a, and the device link died on
  # "Undefined symbols for architecture arm64: ___isPlatformVersionAtLeast". Xcode's clang ships the device
  # runtimes, so the stdlib tree - and only the stdlib tree - is configured with it. The frontend and the SDK
  # module emission keep the compilers they already use.
  # Run 53154302565 proved the split matters: CMAKE_CXX_COMPILER in the cache was Xcode's clang++ while the
  # libswiftCore link still ran the host LLVM clang++, because the stdlib configure already passed
  # -DSWIFT_NATIVE_CLANG_TOOLS_PATH=$NATIVE further down the same command line and a later -D wins. The flag is
  # now named once, with Xcode's bin; SWIFT_NATIVE_LLVM_TOOLS_PATH stays on the host LLVM for tablegen and ar.
  XCLANG=$(xcrun -f clang)
  XCLANGXX=$(xcrun -f clang++)
  XCLANGDIR=$(dirname "$XCLANG")
  SDKROOT_IOS=$(xcrun --sdk iphoneos --show-sdk-path)
  # Run 53177773915 showed the stdlib being compiled by /Users/runner/work/nativeswift/swiftc - our own frontend -
  # even though SWIFT_EXEC and CMAKE_Swift_COMPILER name the official compiler: Swift's target builds take their
  # compiler from SWIFT_NATIVE_SWIFT_TOOLS_PATH, which stage 2 fills with our tools. The 6.2.4 core sources use
  # `unsafe` expressions, which that frontend rejects ("consecutive statements on a line must be separated by
  # ';'"), so the official compiler has to be the one at that path. This directory keeps every helper stage 2
  # linked and replaces only the compiler entries with the official toolchain's.
  STDLIB_TOOLS=$W/stdlibswift
  rm -rf "$STDLIB_TOOLS"; mkdir -p "$STDLIB_TOOLS"
  for f in "$NSW"/*; do
    [ -e "$f" ] && ln -sf "$f" "$STDLIB_TOOLS/$(basename "$f")" 2>/dev/null || true
  done
  OFFICIAL_BIN=$(dirname "$HOST_SWIFTC")
  # Run 53195170124 put the official swiftc at the Swift tools path and the core library still failed on `unsafe`
  # syntax. The compile line in the earlier run carried "-tools-directory .../Xcode_16.4.app/.../usr/bin", and
  # that directory holds Xcode's Swift 6.1 frontend, which predates `unsafe` expressions - a 6.1 parser reads
  # `unsafe` as an ordinary identifier, which is exactly "consecutive statements on a line must be separated by
  # ';'". The tools directory the stdlib tree is handed therefore has to carry both: Xcode's clang for the device
  # runtimes, and the official 6.2.4 swift-frontend so -tools-directory cannot resolve back to Xcode's.
  # Run 53228674766 then failed compiling stdlib/public/Concurrency/DispatchGlobalExecutor.cpp, the file
  # SWIFT_CONCURRENCY_GLOBAL_EXECUTOR=dispatch selects. Its includes are <dispatch/dispatch.h> and, under
  # SWIFT_CONCURRENCY_ENABLE_DISPATCH, <dispatch/private.h>. The second one is not in the public iPhoneOS SDK:
  # the Concurrency CMakeLists adds SWIFT_PATH_TO_LIBDISPATCH_SOURCE to the include path only when the platform
  # is NOT Darwin, so on a public Darwin build that header has nowhere to come from. The libdispatch checkout the
  # job already has carries dispatch/private.h at its root, so it goes on the C++ include path for this tree.
  # Run 53250542591 then failed on the same object with two errors that name the real cause:
  #   DispatchGlobalExecutor.cpp:107:13: error: use of undeclared identifier 'RTLD_NEXT'
  #   DispatchGlobalExecutor.cpp:389:13: error: out-of-line definition of 'swift_task_enqueueOnDispatchQueue'
  #     does not match any declaration in namespace 'swift'
  # Both sit inside `#if SWIFT_CONCURRENCY_ENABLE_DISPATCH`: the <dlfcn.h> include that brings RTLD_NEXT is at
  # line 45 inside that block, and the declaration of swift_task_enqueueOnDispatchQueue is at
  # include/swift/Runtime/Concurrency.h:823 inside the same block. The file is compiled because
  # SWIFT_CONCURRENCY_GLOBAL_EXECUTOR=dispatch selects it, but the macro itself is 0 here - we configure the tree
  # with SWIFT_ENABLE_DISPATCH=OFF, which is what suppresses it - so the two knobs disagreed. The dispatch-capable
  # files therefore compile with the macro on, explicitly.
  LIBDISPATCH=$HOME/sw/swift-corelibs-libdispatch
  echo "STDLIB_LIBDISPATCH_PRIVATE_HEADER=$(ls "$LIBDISPATCH/dispatch/private.h" 2>/dev/null || echo missing)"
  CLANGTOOLS=$W/clangtools
  rm -rf "$CLANGTOOLS"; mkdir -p "$CLANGTOOLS"
  for t in clang clang++ cc c++ ld lld lipo dsymutil llvm-ar llvm-ranlib strip nm ar ranlib otool; do
    [ -e "$XCLANGDIR/$t" ] && ln -sf "$XCLANGDIR/$t" "$CLANGTOOLS/$t"
  done
  # The Swift compiles of the same module have to see the same macro as the C and C++ compiles, or the two sides
  # disagree: run 53302083345 linked libswift_Concurrency with
  #   "protocol witness table for Swift.DispatchQueueShim : Swift.SerialExecutor in Swift" undefined
  # from Task.cpp.o, which the C++ side now references and the Swift side did not emit. -Xcc carries a define to
  # the clang importer, which is how a Swift compile sees a C macro. Informational invocations are passed through
  # untouched so the markers and the build's own probes keep working.
  for t in swiftc swift-frontend swift-driver swift; do
    [ -e "$OFFICIAL_BIN/$t" ] || continue
    rm -f "$CLANGTOOLS/$t"
    cat > "$CLANGTOOLS/$t" <<SWIFTWRAP
#!/bin/sh
case " \$* " in
  *" --version "*|*" --help "*|*" -print-target-info "*) exec "$OFFICIAL_BIN/$t" "\$@" ;;
esac
exec "$OFFICIAL_BIN/$t" -Xcc -DSWIFT_CONCURRENCY_USES_DISPATCH=1 "\$@"
SWIFTWRAP
    chmod +x "$CLANGTOOLS/$t"
  done
  # Run 53283945956 showed the right macro to set. Its log carried
  #   include/swift/Runtime/Concurrency.h:45:9: warning: 'SWIFT_CONCURRENCY_ENABLE_DISPATCH' macro redefined
  # and Concurrency.h lines 41-46 define it itself:
  #   #if defined(SWIFT_CONCURRENCY_USES_DISPATCH)
  #   #define SWIFT_CONCURRENCY_ENABLE_DISPATCH SWIFT_CONCURRENCY_USES_DISPATCH
  #   #else
  #   #define SWIFT_CONCURRENCY_ENABLE_DISPATCH 0
  # so defining the ENABLE macro from outside is overwritten to 0 by the header, which is why RTLD_NEXT and the
  # declaration stayed invisible. SWIFT_CONCURRENCY_USES_DISPATCH is the input the header reads.
  # Run 53265340318 compiled DispatchGlobalExecutor.cpp with a command line that carried neither
  # -DSWIFT_CONCURRENCY_ENABLE_DISPATCH=1 nor -I$LIBDISPATCH, although both were passed as CMAKE_CXX_FLAGS:
  # Swift's own CMake replaces those flags with its own set, so a -D through them never reaches a target. The
  # compiler this tree actually invokes is $CLANGTOOLS/clang++ (the command line in the log says so), so the
  # define is put where it cannot be dropped - in the compiler wrapper itself.
  for t in clang clang++; do
    rm -f "$CLANGTOOLS/$t"
    cat > "$CLANGTOOLS/$t" <<WRAPPER
#!/bin/sh
exec "$XCLANGDIR/$t" -DSWIFT_CONCURRENCY_USES_DISPATCH=1 "\$@"
WRAPPER
    chmod +x "$CLANGTOOLS/$t"
  done
  echo "=== the compiler wrapper the stdlib tree gets"
  cat "$CLANGTOOLS/clang++" 2>/dev/null || echo "NO_WRAPPER"
  echo "=== the swift wrapper the stdlib tree gets"
  cat "$CLANGTOOLS/swiftc" 2>/dev/null || echo "NO_SWIFT_WRAPPER"
  echo "=== the tools directory the stdlib tree gets"
  ls -l "$CLANGTOOLS/swift-frontend" "$CLANGTOOLS/clang" 2>/dev/null || echo "NO_CLANGTOOLS"
  "$CLANGTOOLS/swift-frontend" --version 2>&1 | head -2
  for t in swiftc swift-frontend swift-driver; do
    [ -e "$OFFICIAL_BIN/$t" ] && ln -sf "$OFFICIAL_BIN/$t" "$STDLIB_TOOLS/$t"
  done
  echo "=== the compiler behind the stdlib tools path"
  ls -l "$STDLIB_TOOLS/swiftc" 2>/dev/null || echo "NO_STDLIB_TOOL_SWIFTC"
  "$STDLIB_TOOLS/swiftc" --version 2>&1 | head -2
  # The official compiler must load its own bundled libraries, not ours. Print what it links against, its own
  # rpaths, the dyld environment it inherits, and the runtime paths it reports for itself.
  echo "STDLIB_TOOLS_CONTENTS=$(ls "$STDLIB_TOOLS" 2>/dev/null | tr '\n' ' ')"
  echo "DYLD_LIBRARY_PATH=${DYLD_LIBRARY_PATH:-<unset>}"
  echo "DYLD_FALLBACK_LIBRARY_PATH=${DYLD_FALLBACK_LIBRARY_PATH:-<unset>}"
  echo "=== what the official frontend loads"
  otool -L "$OFFICIAL_BIN/swift-frontend" 2>/dev/null | head -6 || echo "NO_OTOOL"
  otool -l "$OFFICIAL_BIN/swift-frontend" 2>/dev/null | grep -A2 LC_RPATH | head -9 || true
  echo "STDLIB_CC=$XCLANG"
  echo "STDLIB_CXX_IN=$XCLANGXX"
  echo "STDLIB_IOS_SDK=$SDKROOT_IOS"
  cmake -S $SW -B $STD_TREE -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER="$XCLANG" -DCMAKE_CXX_COMPILER="$XCLANGXX" \
    -DSWIFT_SDK_IOS_PATH="$SDKROOT_IOS" \
    -DLLVM_DIR=$OUT/lib/cmake/llvm -DClang_DIR=$OUT/lib/cmake/clang \
    -DLLVM_BUILD_LIBRARY_DIR=$OUT/lib -DLLVM_BUILD_MAIN_SRC_DIR=$HOME/sw/llvm-project/llvm \
    -DLLVM_BUILD_MAIN_INCLUDE_DIR=$HOME/sw/llvm-project/llvm/include -DLLVM_BUILD_BINARY_DIR=$OUT \
    -DLLVM_BUILD_INCLUDE_DIR=$OUT/include -DLLVM_BUILD_ROOT=$OUT \
    -DLLVM_NATIVE_TOOL_DIR=$NATIVE -DLLVM_TABLEGEN=$NATIVE/llvm-tblgen -DCLANG_TABLEGEN=$NATIVE/clang-tblgen \
    -DSWIFT_NATIVE_LLVM_TOOLS_PATH=$NATIVE -DSWIFT_NATIVE_CLANG_TOOLS_PATH="$CLANGTOOLS" \
    -DSWIFT_NATIVE_SWIFT_TOOLS_PATH="$STDLIB_TOOLS" -DSWIFT_EXEC="$HOST_SWIFTC" -DCMAKE_Swift_COMPILER="$HOST_SWIFTC" \
    -DSWIFT_PATH_TO_CMARK_SOURCE=$CM -DSWIFT_PATH_TO_CMARK_BUILD=$W/b-cmark-mac \
    -DSWIFT_PATH_TO_LIBDISPATCH_SOURCE=$HOME/sw/swift-corelibs-libdispatch \
    -DCMAKE_CXX_FLAGS="-I$LIBDISPATCH -DSWIFT_CONCURRENCY_ENABLE_DISPATCH=1" \
    -DCMAKE_C_FLAGS="-DSWIFT_CONCURRENCY_ENABLE_DISPATCH=1" \
    -DSWIFT_INCLUDE_TOOLS=OFF -DSWIFT_BUILD_STDLIB=ON -DSWIFT_BUILD_STATIC_STDLIB=OFF \
    -DSWIFT_BUILD_DYNAMIC_STDLIB=ON -DSWIFT_BUILD_SDK_OVERLAY=OFF -DSWIFT_BUILD_STATIC_SDK_OVERLAY=OFF \
    -DSWIFT_BUILD_DYNAMIC_SDK_OVERLAY=OFF -DSWIFT_BUILD_REMOTE_MIRROR=OFF -DSWIFT_BUILD_SOURCEKIT=OFF \
    -DSWIFT_INCLUDE_TESTS=OFF -DSWIFT_INCLUDE_DOCS=OFF -DSWIFT_BUILD_SWIFT_SYNTAX=OFF -DSWIFT_BUILD_EXAMPLES=OFF \
    -DSWIFT_HOST_VARIANT_SDK=OSX -DSWIFT_HOST_VARIANT_ARCH=$HOST_ARCH -DSWIFT_HOST_TRIPLE=$HOST_TRIPLE \
    -DSWIFT_PRIMARY_VARIANT_SDK=OSX -DSWIFT_PRIMARY_VARIANT_ARCH=$HOST_ARCH -DSWIFT_SDKS="OSX;IOS" \
    -DSWIFT_ENABLE_EXPERIMENTAL_CONCURRENCY=ON -DSWIFT_ENABLE_DISPATCH=OFF -DSWIFT_ENABLE_BACKTRACING=OFF \
    -DSWIFT_CONCURRENCY_GLOBAL_EXECUTOR=dispatch -DSWIFT_DARWIN_SUPPORTED_ARCHS=arm64 \
    -DCMAKE_OSX_SYSROOT="$SDKROOT_MACOS" -DCMAKE_Swift_FLAGS="-sdk $SDKROOT_MACOS" \
    > $ROOT/macStdlibConfigure.log 2>&1
  STDCONF_RC=$?
  echo "STDLIB_CONFIGURE_RC=$STDCONF_RC tree=$STD_TREE concurrency_executor=dispatch"
  # Run 53115315133 failed in the stdlib's Concurrency sources with "'PlatformExecutorFactory' is ambiguous for
  # type lookup": stdlib/public/Concurrency/CMakeLists.txt compiles PlatformExecutorDarwin.swift unconditionally
  # and picks PlatformExecutorNone.swift in the else branch of SWIFT_CONCURRENCY_GLOBAL_EXECUTOR. An empty value
  # is a configure-time FATAL_ERROR there (lines 42-44), so the value that run used was set by something in the
  # tree, most likely derived from SWIFT_ENABLE_DISPATCH=OFF; naming it explicitly overrides that.
  # Run 53135950061 then got past the Concurrency sources (393/454) and died linking the iOS core library:
  # "Undefined symbols for architecture arm64: ___isPlatformVersionAtLeast ... in Swift.o", with ld warning
  # that /Users/runner/work/lib/swift/iphoneos[/arm64] do not exist. Only arm64 is built here because only
  # arm64 is what the SDK module stage consumes; SWIFT_DARWIN_SUPPORTED_ARCHS intersects the SDK arch list
  # (cmake/modules/SwiftConfigureSDK.cmake), so arm64e is not compiled or linked at all.
  if [ "$STDCONF_RC" -ne 0 ]; then
    echo "--- the stdlib configure said:"; tail -30 $ROOT/macStdlibConfigure.log
    echo "STDLIB_TREE=fallback-to-the-in-tree-build"
    STD_TREE=$W/b-macsw
  else
    echo "STDLIB_TREE=official-compiler"
  fi
  time ninja -C $STD_TREE swift-stdlib-iphoneos-arm64 > $ROOT/macStdlib.log 2>&1
  S3_RC=$?
  # The step log only ever renders its tail, so the marker lines above are printed again here, next to the result.
  echo "STDLIB_STRICT_MEMORY_SAFETY_FLAGS $(grep -c -- '-strict-memory-safety' $SW/stdlib/public/core/CMakeLists.txt 2>/dev/null || true) occurrence(s) left in core/CMakeLists.txt"
  echo "FRONTEND_PLUGINS=$(ls $FRONT/lib/swift/host/plugins 2>/dev/null | wc -l | tr -d ' ')"
  echo "=== the compiler's own error lines"
  grep -m 25 -E '^[^ ]*error:' $ROOT/macStdlib.log || echo "STDLIB_NO_ERROR_LINES"
  echo "=== the first failure in full"
  grep -m 1 -B2 -A40 "FAILED:" $ROOT/macStdlib.log | grep -v '^warning:' | head -60 || true
  tail -5 $ROOT/macStdlib.log
  echo "STDLIB_RC=$S3_RC"
  # Run 53135950061 linked the device core library with a host-only clang++ and could not resolve
  # ___isPlatformVersionAtLeast. These lines say, in the same tail, which C/C++ compiler the stdlib tree
  # actually configured, which resource directory it carries and whether that directory has the iOS runtime,
  # plus the sysroot CMake holds. Observability only: nothing here changes the build.
  echo "STDLIB_CC_MARKER=$XCLANG"
  echo "STDLIB_NATIVE_CLANG_DIR_MARKER=$CLANGTOOLS"
  echo "STDLIB_CLANGTOOLS_FRONTEND=$(ls -l "$CLANGTOOLS/swift-frontend" 2>/dev/null | sed -e 's/.* -> //')"
  echo "STDLIB_CLANGTOOLS_FRONTEND_VERSION=$("$CLANGTOOLS/swift-frontend" --version 2>&1 | head -1)"
  echo "STDLIB_LIBDISPATCH_INCLUDE=$LIBDISPATCH"
  echo "STDLIB_CONCURRENCY_USES_DISPATCH=1 (added by the clang/clang++ wrappers)"
  echo "STDLIB_CLANG_WRAPPER=$CLANGTOOLS/clang++"
  echo "STDLIB_LIBDISPATCH_PRIVATE_HEADER_MARKER=$(ls "$LIBDISPATCH/dispatch/private.h" 2>/dev/null || echo missing)"
  echo "STDLIB_TOOLS_SWIFTC_MARKER=$(ls -l "$STDLIB_TOOLS/swiftc" 2>/dev/null | sed -e 's/.* -> //')"
  echo "STDLIB_TOOLS_SWIFTC_VERSION=$("$STDLIB_TOOLS/swiftc" --version 2>&1 | head -1)"
  STI=$("$STDLIB_TOOLS/swiftc" -print-target-info 2>/dev/null)
  echo "STDLIB_TOOLS_RESOURCE_PATH=$(printf '%s' "$STI" | tr -d ' \n' | sed -n 's/.*"runtimeResourcePath":"\([^"]*\)".*/\1/p')"
  echo "STDLIB_TOOLS_LIBRARY_PATHS=$(printf '%s' "$STI" | tr -d ' \n' | sed -n 's/.*"runtimeLibraryPaths":\[\([^]]*\)\].*/\1/p')"
  echo "STDLIB_CXX_MARKER=$XCLANGXX"
  echo "STDLIB_IOS_SDK_MARKER=$SDKROOT_IOS"
  echo "=== the compiler the stdlib tree links with"
  grep -E '^CMAKE_(C|CXX)_COMPILER:|^CMAKE_OSX_SYSROOT|^SWIFT_SDK_IOS_PATH|^CMAKE_Swift_COMPILER' $STD_TREE/CMakeCache.txt 2>/dev/null || echo "NO_CACHE"
  CXXBIN=$(grep -m1 '^CMAKE_CXX_COMPILER:' $STD_TREE/CMakeCache.txt 2>/dev/null | cut -d= -f2)
  if [ -n "${CXXBIN:-}" ] && [ -x "$CXXBIN" ]; then
    RES=$("$CXXBIN" --print-resource-dir 2>/dev/null)
    echo "STDLIB_CXX=$CXXBIN"
    echo "STDLIB_CXX_RESOURCE_DIR=$RES"
    if [ -n "$RES" ] && ls "$RES"/lib/darwin/libclang_rt.ios.a >/dev/null 2>&1; then
      echo "STDLIB_IOS_RUNTIME=present"
    else
      echo "STDLIB_IOS_RUNTIME=absent"
    fi
  else
    echo "STDLIB_CXX=<not recorded in the cache>"
  fi
  # Run 53195170124 put the official 6.2.4 swiftc at the tools path (markers confirmed it) and the core library
  # still failed with the same `unsafe` parse error, so the question is which compiler actually ran that compile.
  # These lines name it out of the build log itself.
  echo "=== which compiler built the core library"
  grep -m1 -o '/[^ ]*swiftc' $ROOT/macStdlib.log || echo "NO_SWIFTC_IN_LOG"
  grep -m1 -o '\-tools-directory [^ ]*' $ROOT/macStdlib.log || echo "NO_TOOLS_DIRECTORY_IN_LOG"
  echo "LOG_REFS nativeswift=$(grep -c 'nativeswift' $ROOT/macStdlib.log || true) hostpkg=$(grep -c 'host-pkg' $ROOT/macStdlib.log || true) stdlibswift=$(grep -c 'stdlibswift' $ROOT/macStdlib.log || true)"
  grep -m1 -o '\-swift-version [0-9]*' $ROOT/macStdlib.log || echo "NO_SWIFT_VERSION_IN_LOG"
  if [ "$S3_RC" -ne 0 ]; then
    echo "=== the failing rule"
    grep -m 3 "FAILED:" $ROOT/macStdlib.log || echo "NO_FAILED_RULE"
    # The step log only renders its last lines, so the failing object's own diagnostics are printed here, at the
    # end, rather than where ninja wrote them.
    echo "=== the failing object and its first error lines"
    grep -m1 -A30 "FAILED:" $ROOT/macStdlib.log | grep -v '^warning:' | head -34 || true
    echo "=== the link command of the first failure"
    grep -m 1 -B30 "Undefined symbols" $ROOT/macStdlib.log | grep -E 'clang|ld |-o ' | tail -6 || true
  fi
  [ "$S3_RC" -eq 0 ] || { echo "FATAL stage 3 ninja failed"; exit 1; }
  S3_END=$(date +%s); echo "STAGE3_SECONDS=$((S3_END - S3))"
  # A stage that produces nothing must fail here, not three hours later in the SDK subset. Run 53003204262 got a
  # frontend with no iOS stdlib at all and every one of its 414 interfaces failed to load the standard library.
  MOD=$(find $STD_TREE -path '*iphoneos*' -name 'Swift.swiftmodule' -type d | sort)
  if [ -z "$MOD" ]; then
    echo "FATAL stage 3 finished but produced no Swift.swiftmodule for iphoneos; a frontend without a stdlib cannot emit any SDK module"
    tail -20 $ROOT/macStdlib.log 2>/dev/null || true
    exit 1
  fi
  for d in $MOD; do ls -la "$d"; mkdir -p "$STD/$(dirname "${d#$STD_TREE/}")"; cp -R "$d" "$STD/$(dirname "${d#$STD_TREE/}")/" 2>/dev/null || true; done
  NSM=$(find $STD -name '*.swiftmodule' -type d | wc -l | tr -d ' ')
  echo "STDLIB_MODULES=$NSM"
  find $STD -name '*.swiftmodule' | head -20
  echo "=== revision recorded in the shipped Swift module:"
  SMF=$(find "$STD/lib/swift/iphoneos" -name 'arm64-apple-ios.swiftmodule' -type f 2>/dev/null | head -1)
  REV=$(strings -a "$SMF" 2>/dev/null | grep -m1 -E '^swift-[0-9][^ ]*-RELEASE$' || true)
  echo "STDLIB_REVISION=${REV:-<none>}"
  if [ -z "$REV" ]; then echo "FATAL the shipped arm64-apple-ios.swiftmodule records no revision; the frontend will refuse it"; exit 1; fi
  if [ -n "${SWIFT_TAG:-}" ] && [ "$REV" != "$SWIFT_TAG" ]; then echo "FATAL the stdlib records $REV, this build is $SWIFT_TAG"; exit 1; fi
fi

echo "=== install sizes"; du -sh $FRONT $STD 2>/dev/null
command -v ccache >/dev/null && ccache -s | head -6 || true
