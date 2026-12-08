#!/bin/bash
set -euo pipefail
ROOT=$PWD
sudo xcode-select -s /Applications/Xcode_16.4.app
which xcodegen || brew install xcodegen
chmod +x out-mac/odcc-test
O=$ROOT/nsout; mkdir -p $O; trap "rm -rf $O/x $O/sdk.zip" EXIT
bash tools/build_sdk.sh $ROOT/out-mac/clang-resource/include $O/sdk.zip
mkdir -p $O/x && (cd $O/x && unzip -q ../sdk.zip)
SUB=$O/x/iPhoneOS.sdk; RES=$O/x/clang
# repo layout like iLabyrinth: xcodeproj in iOS/, vendored MRC library outside it, per-file flags
R=$O/proj/repo-master; mkdir -p $R/iOS/Classes $R/Vendor/mrc/include
cd $R
cat > Vendor/mrc/include/Box.h <<'EOP'
#import <Foundation/Foundation.h>
@interface Box : NSObject { id _v; }
- (id)value; - (void)setValue:(id)v;
@end
EOP
# manual retain/release code: fails under ARC (retain/release unavailable)
cat > Vendor/mrc/Box.m <<'EOP'
#import "Box.h"
@implementation Box
- (id)value { return _v; }
- (void)setValue:(id)v { [v retain]; [_v release]; _v = v; }
- (void)dealloc { [_v release]; [super dealloc]; }
@end
EOP
cat > iOS/Classes/main.m <<'EOP'
#import <UIKit/UIKit.h>
#import "AppDelegate.h"
int main(int argc, char *argv[]) { @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class])); } }
EOP
cat > iOS/Classes/AppDelegate.h <<'EOP'
#import <UIKit/UIKit.h>
@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@end
EOP
cat > iOS/Classes/AppDelegate.m <<'EOP'
#import "AppDelegate.h"
#import "Box.h"
@implementation AppDelegate
- (BOOL)application:(UIApplication *)a didFinishLaunchingWithOptions:(NSDictionary *)o { Box *b = [Box new]; [b setValue:@"hi"]; return [[b value] length] == 2; }
@end
EOP
cd iOS
cat > project.yml <<'EOP'
name: Lab
options: {bundleIdPrefix: com.nested}
targets:
  Lab:
    type: application
    platform: iOS
    deploymentTarget: "9.0"
    sources:
      - path: Classes
      - path: ../Vendor/mrc/Box.m
        compilerFlags: ["-fno-objc-arc"]
    info: {path: Classes/Info.plist, properties: {CFBundleDisplayName: Lab}}
    settings: {base: {PRODUCT_BUNDLE_IDENTIFIER: com.nested.lab, CODE_SIGNING_ALLOWED: NO, CLANG_ENABLE_OBJC_ARC: NO, HEADER_SEARCH_PATHS: ["$(SRCROOT)/../Vendor/mrc/include"]}}
EOP
xcodegen; grep -n 'COMPILER_FLAGS\|CLANG_ENABLE_OBJC_ARC\|HEADER_SEARCH' Lab.xcodeproj/project.pbxproj | head -5
cd $ROOT/app && swiftc -O Sources/ZipArchive.swift Sources/IPAPackager.swift Sources/ProjectPlan.swift Sources/ProjectBuilder.swift Sources/HeaderAliases.swift Tests/proj/main.swift -o $O/projtest 2>&1 | grep -v warning | head -30 || true; cd $ROOT
echo "=== nested xcodeproj + MRC + per-file flags"
$O/projtest $O/proj $ROOT/out-mac/odcc-test $SUB $RES 18.5 $O/Nested.ipa $O/work
unzip -tq $O/Nested.ipa
echo "=== same project with project-wide ARC unspecified and no per-file flag: should auto-retry"
sed -i 's/CLANG_ENABLE_OBJC_ARC = NO;//; s/-fno-objc-arc//' $R/iOS/Lab.xcodeproj/project.pbxproj
$O/projtest $O/proj $ROOT/out-mac/odcc-test $SUB $RES 18.5 $O/Nested2.ipa $O/work2 | grep -E 'PLAN|clang|retry|PROJTEST|min iOS'
