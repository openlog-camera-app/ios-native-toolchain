set +uo pipefail
# How many distinct places in the 6.1.2 (Xcode 16.4) Swift interfaces fail to build under a 6.2.4 frontend?
# Builds the interface-only SDK subset the pipeline already ships, then compiles every interface in the core
# module list with Xcode 26.3's 6.2.4 frontend and groups the errors by site.
X16=/Applications/Xcode_16.4.app
X26=/Applications/Xcode_26.3.app
export DEVELOPER_DIR=$X16/Contents/Developer
SDK16=$(xcrun --sdk iphoneos --show-sdk-path)
RES16="$(xcrun clang -print-resource-dir)/include"
FRONT=$X26/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend
echo "== SDK 16: $SDK16"
echo "== 6.2.4 frontend: $($FRONT -version 2>&1 | head -1)"

OUTZIP=$PWD/sdk16-ifaces.zip
echo "== building the interface-only subset (no module emission)"
HOSTFRONT="" PREMODS="" bash tools/build_sdk.sh "$RES16" "$OUTZIP" "" "" > build_sdk.log 2>&1
echo "build_sdk rc=$?"; tail -3 build_sdk.log

T=$(mktemp -d); unzip -q "$OUTZIP" -d "$T" || { echo "FATAL subset did not unpack"; exit 1; }
SDK=$T/iPhoneOS.sdk; RESD=$T/swiftres
echo "== subset interfaces: $(find "$SDK" -name '*-apple-ios.swiftinterface' | wc -l | tr -d ' ')"

LIST=tools/module-list-core.txt
CACHE=$(mktemp -d); ERRS=$T/errors.txt; : > "$ERRS"
N=0; FAIL=0
while IFS= read -r IF; do
  [ -z "$IF" ] && continue
  MOD=$(basename "$(dirname "$IF")" .swiftmodule)
  if [ -f "$LIST" ] && ! grep -qxF "$MOD" "$LIST"; then continue; fi
  N=$((N+1))
  EXTRA=""
  [ "$MOD" = "Swift" ] && EXTRA="-parse-stdlib"
  if "$FRONT" -compile-module-from-interface "$IF" -o "$T/$MOD.swiftmodule" -module-name "$MOD" \
      -target arm64-apple-ios15.0 -sdk "$SDK" -resource-dir "$RESD" -module-cache-path "$CACHE" $EXTRA \
      > "$T/$MOD.log" 2>&1; then
    :
  else
    FAIL=$((FAIL+1))
    grep -E 'error:' "$T/$MOD.log" | sed "s#^#[$MOD] #" >> "$ERRS"
  fi
done <<< "$(find "$SDK" -name '*-apple-ios.swiftinterface' | sort)"

echo "== interfaces tried: $N, failed: $FAIL"
echo "== total error lines: $(wc -l < "$ERRS" | tr -d ' ')"
echo "== errors by module:"
sed -E 's/^\[([^]]+)\].*/\1/' "$ERRS" | sort | uniq -c | sort -rn | head -25
echo "== distinct error texts (file:line stripped):"
sed -E 's/^\[[^]]+\] //' "$ERRS" | sed -E 's/^[^ ]*: error: //' | sed -E 's/'"'"'[^'"'"']*'"'"'/X/g' | sort | uniq -c | sort -rn | head -25
echo "== every error site, verbatim:"
cat "$ERRS" | head -80
echo "== done"
