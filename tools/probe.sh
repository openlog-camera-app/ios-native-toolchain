set +e
# Two questions for the lift: where UIUtilities/UIDefines.h lives in the SDK (module emission failed on it), and
# the exact frontend and SDK-stamp strings for Xcode 26.2, whose Swift 6.2.3 family matches the 26.2 SDK.
for X in /Applications/Xcode_26.2.app /Applications/Xcode_26.3.app; do
  export DEVELOPER_DIR=$X/Contents/Developer
  echo "======== $X"
  SDK=$(xcrun --sdk iphoneos --show-sdk-path); echo "== sdk: $SDK"
  echo "== frontend: $(xcrun swiftc --version 2>&1 | head -1)"
  echo "== SDK Swift stamp: $(grep -m1 'swift-compiler-version' "$SDK/usr/lib/swift/Swift.swiftmodule/arm64e-apple-ios.swiftinterface" 2>/dev/null)"
  echo "== UIKit stamp: $(grep -m1 'swift-compiler-version' "$SDK/System/Library/Frameworks/UIKit.framework/Modules/UIKit.swiftmodule/arm64e-apple-ios.swiftinterface" 2>/dev/null)"
  echo "== UIKit headers top:"; ls "$SDK/System/Library/Frameworks/UIKit.framework/Headers" 2>/dev/null | head -8
  echo "== UIKit headers subdirs: $(find "$SDK/System/Library/Frameworks/UIKit.framework/Headers" -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
  echo "== UIUtilities anywhere in the SDK:"; find "$SDK" -type d -name UIUtilities 2>/dev/null | head -5
  echo "== UIDefines.h anywhere in the SDK:"; find "$SDK" -name 'UIDefines.h' 2>/dev/null | head -5
  echo "== UIKitDefines.h include line:"; grep -n 'include' "$SDK/System/Library/Frameworks/UIKit.framework/Headers/UIKitDefines.h" 2>/dev/null | head -5
  echo "== private headers dirs: $(ls -d "$SDK/System/Library/Frameworks/UIKit.framework/PrivateHeaders" 2>/dev/null)"
  echo "== framework header dirs count: $(find "$SDK/System/Library/Frameworks" -maxdepth 2 -name Headers -type d 2>/dev/null | wc -l | tr -d ' ')"
done
echo "== done"
