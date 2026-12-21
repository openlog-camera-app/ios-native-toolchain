#!/bin/bash
# Build and LINK a real iOS 15 target against the 26.2 subset with our own compiler and our own lld.
# The questions: does the link succeed, what does it link against, and do the @inlinable bodies from the newer
# stdlib pull in runtime symbols that only exist on newer iOS (which would mean bundling the Swift
# back-deployment libraries into the app).
#
# usage: linkprobe26.sh <run holding sdk26.zip> <run holding swfront-mac> <run holding swllvm-mac>
set -uo pipefail
SDK_RUN=${1:?}; FRONT_RUN=${2:?}; LLVM_RUN=${3:?}
ROOT=$PWD
mkdir -p timing && cd timing
fetch() {
  python3 - "$1" "$2" "$3" <<'PY'
import json, os, subprocess, sys
run, name, dest = sys.argv[1], sys.argv[2], sys.argv[3]
tok = os.environ.get("GITHUB_TOKEN",""); repo = os.environ["GITHUB_REPOSITORY"]
out = subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                      "https://api.github.com/repos/%s/actions/runs/%s/artifacts" % (repo, run)], capture_output=True, text=True).stdout
ids = {a["name"]: a["id"] for a in json.loads(out).get("artifacts", [])}
pick = next((n for n in (name, "sdk26", "sdk.zip", "app-out") if n in ids), None)
if not pick:
    print("FATAL no %s in run %s (have: %s)" % (name, run, ", ".join(ids) or "none")); sys.exit(1)
subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                "-o",dest,"https://api.github.com/repos/%s/actions/artifacts/%d/zip" % (repo, ids[pick])], check=True)
print("downloaded", pick, os.path.getsize(dest), "bytes")
PY
}
fetch "$SDK_RUN" sdk26 sdkart.zip
fetch "$FRONT_RUN" swfront-mac swf.zip
fetch "$LLVM_RUN" swllvm-mac llvm.zip
mkdir -p sdkart swf llvm && unzip -qo sdkart.zip -d sdkart && unzip -qo swf.zip -d swf && unzip -qo llvm.zip -d llvm
Z=$(find sdkart -name 'sdk26.zip' | head -1); [ -n "$Z" ] || { echo "FATAL no sdk26.zip in the artifact"; exit 1; }
W=$ROOT/timing/work; mkdir -p "$W" && (cd "$W" && unzip -qo "$ROOT/timing/$Z")
FRONT=$ROOT/timing/swf/swfront-mac/bin/swift-frontend; chmod +x "$FRONT" 2>/dev/null
LLD=$(find "$ROOT/timing/llvm" -name 'ld64.lld*' -o -name 'ld.lld*' | head -1)
X27=$(ls -d /Applications/Xcode_26.3.app 2>/dev/null || echo /Applications/Xcode.app)
echo "== lld in the llvm artifact: $(find "$ROOT/timing/llvm" -maxdepth 5 -name 'ld*lld*' | head -5 | tr '\n' ' ')"
if [ -z "$LLD" ]; then LLD=$(xcrun -f ld); echo "== our lld is not in that artifact; interim linker is $LLD"; fi
SWIFTLIBDIR=$(dirname "$(find "$W/iPhoneOS.sdk" "$X27/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift" -name 'libswiftCore.tbd' -o -name 'libswiftCore.dylib' 2>/dev/null | head -1)")
echo "== swift runtime stub dir: ${SWIFTLIBDIR:-<none in the SDK>}"
echo "== libswiftCore* in the SDK: $(find "$W/iPhoneOS.sdk" -name 'libswiftCore*' | head -4 | tr '\n' ' ')"
echo "== our frontend: $("$FRONT" -version | head -1)"
echo "== our linker: ${LLD:-<none found>}"
[ -n "$LLD" ] && chmod +x "$LLD" && "$LLD" --version 2>&1 | head -2
echo "== llvm artifact holds (bin):"; find "$ROOT/timing/llvm" -maxdepth 4 -type d -name bin | head -2 | while read -r d; do ls "$d" | head -12 | tr '\n' ' '; echo; done
echo "== SDK swift dylibs/tbd for iOS: $(find "$W/iPhoneOS.sdk/usr/lib/swift/iphoneos" -maxdepth 1 \( -name '*.tbd' -o -name '*.dylib' \) 2>/dev/null | wc -l | tr -d ' ')"
ls "$W/iPhoneOS.sdk/usr/lib/swift/iphoneos" 2>/dev/null | head -8 | tr '\n' ' '; echo
echo "== compatibility libs in the SDK: $(find "$W/iPhoneOS.sdk" -name 'libswiftCompatibility*' 2>/dev/null | wc -l | tr -d ' ')"

# A binaries-only tree: the subset ships the modules with Apple's interfaces beside them, and the compiler
# prefers the interface when both sit in one directory. This is the same tree the app gets as <sdk>/binmods.
BIN=$W/binmods; mkdir -p "$BIN"
for d in "$W"/iPhoneOS.sdk/usr/lib/swift/*.swiftmodule "$W"/iPhoneOS.sdk/System/Library/Frameworks/*/Modules/*.swiftmodule; do
  [ -d "$d" ] || continue
  n=$(basename "$d"); mkdir -p "$BIN/$n"
  cp "$d"/*-apple-ios.swiftmodule "$BIN/$n"/ 2>/dev/null
done
echo "== binaries-only tree: $(find "$BIN" -name '*-apple-ios.swiftmodule' | wc -l | tr -d ' ') modules, $(find "$BIN" -name '*.swiftinterface' | wc -l | tr -d ' ') interfaces"

cat > "$W/main.swift" <<'EOC'
import Foundation
public struct Report {
    public static func run(_ values: [Int]) -> String {
        let sorted = values.sorted()
        let joined = sorted.map { String($0) }.joined(separator: ",")
        return "\(joined) \(Date().timeIntervalSince1970 > 0)"
    }
}
EOC
echo "== compile (default invocation, binmods first on the import path)"
t0=$(date +%s)
( cd "$W" && "$FRONT" -c -parse-as-library -module-name Report -target arm64-apple-ios15.0 \
    -sdk "$W/iPhoneOS.sdk" -resource-dir "$W/swiftres" -module-cache-path "$W/cache" \
    -I "$BIN" -Xcc -fmodules-cache-path="$W/cache" -Xcc -isysroot -Xcc "$W/iPhoneOS.sdk" \
    -O -Rmodule-loading -runtime-compatibility-version none \
    -disable-autolinking-runtime-compatibility-dynamic-replacements \
    -disable-autolinking-runtime-compatibility-concurrency \
    main.swift -o "$W/main.o" ) > "$W/cc.log" 2>&1
echo "   rc=$? in $(( $(date +%s) - t0 ))s"
echo "   Swift source: $(grep -a "source:" "$W/cc.log" | grep -a "'Swift'" | head -1 | sed 's/.*source:/source:/' | cut -c1-150)"
echo "   errors: $(grep -a 'error:' "$W/cc.log" | head -3 | tr '\n' ' ' | cut -c1-300)"

if [ -n "${LLD:-}" ] && [ -f "$W/main.o" ]; then
  echo "== link with our lld"
  t0=$(date +%s)
  ( cd "$W" && "$LLD" -arch arm64 -platform_version ios 15.0 26.2 -syslibroot "$W/iPhoneOS.sdk" \
      -o "$W/Report" main.o -lSystem -lobjc ${SWIFTLIBDIR:+-L"$SWIFTLIBDIR"} -lswiftCore ) > "$W/ld.log" 2>&1
  echo "   rc=$? in $(( $(date +%s) - t0 ))s"
  echo "   linker output: $(head -6 "$W/ld.log" | tr '\n' ' ' | cut -c1-400)"
  if [ -f "$W/Report" ]; then
    echo "   == otool -L:"; otool -L "$W/Report" | head -8
    echo "   == undefined swift runtime symbols (first 12):"
    nm -u "$W/Report" 2>/dev/null | grep -i swift | head -12
    echo "   == count of undefined swift symbols: $(nm -u "$W/Report" 2>/dev/null | grep -ci swift)"
    echo "   == compatibility libraries linked: $(otool -L "$W/Report" | grep -c swiftCompatibility)"
  fi
fi
echo "LINKPROBE_DONE"
