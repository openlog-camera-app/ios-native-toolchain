#!/bin/bash
# Validate the SDK subset suffices to compile+link Swift for iOS (using Xcode's own swift-frontend, same version family).
set -uo pipefail
swiftc --version 2>&1 | head -2
RES=$(clang -print-resource-dir)/include
bash tools/build_sdk.sh "$RES" /tmp/sdk.zip 2>&1 | tail -15
mkdir -p /tmp/s && cd /tmp/s && unzip -qo /tmp/sdk.zip && SUB=/tmp/s/iPhoneOS.sdk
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
echo "=== frontend compile with SUBSET sdk"
XF=$(xcrun --find swift-frontend)
$XF -frontend -c -primary-file t/main.swift -target arm64-apple-ios15.0 -sdk $SUB -module-name Hello -o t/main.o -parse-as-library 2>&1 | head -30; echo "COMPILE_RC=${PIPESTATUS[0]}"
ls -la t/main.o
echo "=== link with real clang against full SDK (link side uses odcc/ld in app)"
clang -target arm64-apple-ios15.0 -isysroot $(xcrun --sdk iphoneos --show-sdk-path) t/main.o -o t/Hello -framework UIKit -framework Foundation -L$(xcrun --sdk iphoneos --show-sdk-path)/usr/lib/swift -Wl,-rpath,/usr/lib/swift 2>&1 | head; echo "LINK_RC=${PIPESTATUS[0]}"; ls -la t/Hello
