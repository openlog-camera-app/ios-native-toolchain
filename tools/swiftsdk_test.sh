#!/bin/bash
# Validate the SDK subset suffices to compile+link Swift for iOS (using Xcode's own swift-frontend, same version family).
set -uo pipefail
swiftc --version 2>&1 | head -2
RES=$(clang -print-resource-dir)/include
bash tools/build_sdk.sh "$RES" /tmp/sdk.zip 2>&1 | tail -15
mkdir -p /tmp/s && cd /tmp/s && unzip -qo /tmp/sdk.zip && SUB=/tmp/s/iPhoneOS.sdk
# The device frontend is a different build than the SDK's binary .swiftmodule files, so it always
# falls back to .swiftinterface. Delete the binaries here too, so this test parses the same
# (macro-stripped) interfaces the phone will parse instead of silently using the binaries.
echo "binary swiftmodules: $(find $SUB -name '*.swiftmodule' -type f | wc -l), interfaces: $(find $SUB -name '*.swiftinterface' | wc -l)"
find $SUB -name '*.swiftmodule' -type f -delete
echo "after delete: $(find $SUB -name '*.swiftmodule' -type f | wc -l) binaries left"
mkdir -p t && cat > t/main.swift <<'SW'
import Foundation
import UIKit
final class AppDelegate: UIResponder, UIApplicationDelegate {
  var window: UIWindow?
  func application(_ a: UIApplication, didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
    window = UIWindow(frame: UIScreen.main.bounds)
    let l = UILabel(frame: window!.bounds); l.text = "Hello \(Date().timeIntervalSince1970)"; l.textAlignment = .center
    let vc = UIViewController(); vc.view.addSubview(l); window?.rootViewController = vc; window?.makeKeyAndVisible(); return true
  }
}
UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(AppDelegate.self))
SW
FS=$(xcrun --sdk iphoneos --show-sdk-path); echo "full sdk Swift.swiftmodule:"; find $FS/usr/lib/swift -maxdepth 2 -name "Swift.swiftmodule*" | head; echo "toolchain:"; find "$(dirname $(xcrun --find swift-frontend))/../lib/swift" -maxdepth 3 -name "Swift.swiftmodule" | head; find /Applications/Xcode_16.4.app/Contents/Developer/Platforms/iPhoneOS.platform -name "Swift.swiftmodule" -maxdepth 8 | head; echo subset:; find $SUB/usr/lib/swift -maxdepth 2 -name "Swift.swiftmodule*" | head; ls $SUB/usr/lib/swift | head -30
grep -rn "macro " /tmp/s/iPhoneOS.sdk --include=*.swiftinterface | grep -v "^.*//" | head -8; echo RES=$RES; ls /tmp/s/swiftres /tmp/s/swiftres/clang; ls /tmp/s/swiftres/clang/include | head -8; ls /tmp/s/swiftres/clang/include | wc -l; ls "$(dirname $(xcrun --find swift-frontend))/../lib/swift/clang/"; ls -la "$(dirname $(xcrun --find swift-frontend))/../lib/swift/" | head -5
echo "=== frontend compile with SUBSET sdk"
echo "summary of interface errors from the last run (rerun shows them inline)"
XF=$(xcrun --find swift-frontend)
$XF -frontend -c -primary-file t/main.swift -target arm64-apple-ios15.0 -sdk $SUB -resource-dir /tmp/s/swiftres -module-name Hello -runtime-compatibility-version none -disable-autolinking-runtime-compatibility-dynamic-replacements -disable-autolinking-runtime-compatibility-concurrency -o t/main.o 2>&1 | head -60; echo "COMPILE_RC=${PIPESTATUS[0]}"
ls -la t/main.o
echo "=== link with real clang against full SDK (link side uses odcc/ld in app)"
clang -target arm64-apple-ios15.0 -isysroot $(xcrun --sdk iphoneos --show-sdk-path) t/main.o -o t/Hello -framework UIKit -framework Foundation -L$(xcrun --sdk iphoneos --show-sdk-path)/usr/lib/swift -Wl,-rpath,/usr/lib/swift 2>&1 | head; echo "LINK_RC=${PIPESTATUS[0]}"; ls -la t/Hello
