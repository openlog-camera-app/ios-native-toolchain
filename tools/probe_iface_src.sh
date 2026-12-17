set +uo pipefail
# What is at the line the device fails on, and how many places look like it?
X16=/Applications/Xcode_16.4.app
export DEVELOPER_DIR=$X16/Contents/Developer
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
echo "== sdk: $SDK"
IF=$SDK/usr/lib/swift/Swift.swiftmodule/arm64-apple-ios.swiftinterface
[ -f "$IF" ] || { echo "FATAL no $IF"; exit 1; }
echo "== interface lines: $(wc -l < "$IF" | tr -d ' ')"
echo "== lines 10520-10560:"
sed -n '10520,10560p' "$IF" | cat -n | sed 's/^/  /'
echo "== occurrences of FlattenSequence: $(grep -c FlattenSequence "$IF" | tr -d ' ')"
echo "== interfaces in this SDK carrying FlattenSequence:"
grep -rl "FlattenSequence" "$SDK/usr/lib/swift" --include='*.swiftinterface' 2>/dev/null | head -10
echo "== interfaces whose FlattenSequence block has a bare 'return' on its own line:"
for f in $(grep -rl "FlattenSequence" "$SDK/usr/lib/swift" --include='*.swiftinterface' 2>/dev/null | head -10); do
  echo "-- $(basename "$(dirname "$f")"): $(grep -c 'FlattenSequence' "$f" | tr -d ' ')"
done
echo "== a couple of other 6.2-sensitive shapes, counted in Swift.swiftinterface:"
echo "   'inout' lines: $(grep -c 'inout' "$IF" | tr -d ' ')"
echo "   lines with 'Iterator.Element?': $(grep -c 'Iterator.Element?' "$IF" | tr -d ' ')"
echo "== done"
