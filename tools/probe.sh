set +e
# Survey of the Xcodes on this image and the Swift version their iPhoneOS SDK modules were built by.
# Read-only: nothing here builds or installs anything.
echo "== host"; sw_vers -productVersion; uname -m; ls -d /Applications/Xcode*.app

echo "== swift version per Xcode"
for X in /Applications/Xcode*.app; do
  echo "---- $X"
  DEVELOPER_DIR=$X/Contents/Developer xcrun swiftc --version 2>&1 | head -2
done

echo "== iPhoneOS SDK modules per Xcode"
for X in /Applications/Xcode*.app; do
  echo "======== $(basename $X)"
  export DEVELOPER_DIR=$X/Contents/Developer
  SDK=$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null) || { echo "no iphoneos SDK"; continue; }
  echo "sdk: $SDK"
  echo "-- usr/lib/swift:"; ls "$SDK/usr/lib/swift" 2>/dev/null | head -6
  echo "-- Swift.swiftmodule:"; ls "$SDK/usr/lib/swift/Swift.swiftmodule" 2>/dev/null | head -8
  F=$(ls "$SDK"/usr/lib/swift/Swift.swiftmodule/*.swiftinterface 2>/dev/null | head -1)
  if [ -z "$F" ]; then
    TC=$X/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift
    echo "-- toolchain stdlib dirs:"; ls "$TC" 2>/dev/null | head -6
    F=$(ls "$TC"/iphoneos/*.swiftinterface 2>/dev/null | head -1)
  fi
  echo "-- swiftinterface: ${F:-<none found>}"
  [ -n "$F" ] && grep -m3 -E "swift-compiler-version|swift-module-flags|swift-ide-test" "$F"
  echo "-- stdlib binaries:"; ls "$SDK/usr/lib/swift/iphoneos" 2>/dev/null | head -4
  ls "$X"/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/iphoneos 2>/dev/null | head -4
done

echo "== the Swift version the arm64 iOS module in each SDK claims"
for X in /Applications/Xcode*.app; do
  export DEVELOPER_DIR=$X/Contents/Developer
  SDK=$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null) || continue
  for F in "$SDK"/usr/lib/swift/Swift.swiftmodule/arm64-apple-ios.swiftinterface \
           "$X"/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/iphoneos/arm64-apple-ios.swiftinterface; do
    [ -f "$F" ] || continue
    echo "---- $(basename $X): $F"
    grep -m2 -E "swift-compiler-version|swift-module-flags" "$F"
  done
done
echo "== done"
