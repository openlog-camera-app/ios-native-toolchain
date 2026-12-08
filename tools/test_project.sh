#!/bin/bash
set -euo pipefail
ROOT=$PWD
X=$(ls -d /Applications/Xcode_16.4.app); sudo xcode-select -s "$X"
which xcodegen || brew install xcodegen
chmod +x out-mac/odcc-test
O=$ROOT/ptout; mkdir -p $O; trap "rm -rf $O/x $O/sdk.zip" EXIT
bash tools/build_sdk.sh $ROOT/out-mac/clang-resource/include $O/sdk.zip
mkdir -p $O/x && (cd $O/x && unzip -q ../sdk.zip)
SUB=$O/x/iPhoneOS.sdk; RES=$O/x/clang
echo "=== make sample Xcode project (xcodegen -> real project.pbxproj)"
P=$O/proj/repo-main/Demo; mkdir -p $P/Demo/Sub $P/Demo/Assets.xcassets/Pic.imageset $P/Demo/Assets.xcassets/AppIcon.appiconset
cd $P
cat > Demo/main.m <<'EOP'
#import <UIKit/UIKit.h>
#import "AppDelegate.h"
int main(int argc, char *argv[]) { @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class])); } }
EOP
cat > Demo/AppDelegate.h <<'EOP'
#import <UIKit/UIKit.h>
@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@end
EOP
cat > Demo/AppDelegate.m <<'EOP'
#import "AppDelegate.h"
#import "Sub/Greeter.h"
@implementation AppDelegate
- (BOOL)application:(UIApplication *)a didFinishLaunchingWithOptions:(NSDictionary *)o {
  self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
  UIViewController *vc = [UIViewController new]; vc.view.backgroundColor = UIColor.systemBlueColor;
  UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(20,100,350,60)]; l.text = [Greeter greeting]; l.textColor = UIColor.whiteColor; [vc.view addSubview:l];
  self.window.rootViewController = vc; [self.window makeKeyAndVisible]; return YES; }
@end
EOP
cat > Demo/Sub/Greeter.h <<'EOP'
#import <Foundation/Foundation.h>
@interface Greeter : NSObject
+ (NSString *)greeting;
@end
EOP
cat > Demo/Sub/Greeter.m <<'EOP'
#import "Greeter.h"
@implementation Greeter
+ (NSString *)greeting { return [NSString stringWithFormat:@"Hello from a multi-file project %d", ANSWER]; }
@end
EOP
echo '{"hello":"world"}' > Demo/data.json
python3 - <<'EOP'
import struct,zlib
def png(path):
    raw=b''.join(b'\x00'+bytes([255,0,0,255])*8 for _ in range(8))
    def ch(t,d): c=struct.pack('>I',len(d))+t+d; return c+struct.pack('>I',zlib.crc32(t+d)&0xffffffff)
    open(path,'wb').write(b'\x89PNG\r\n\x1a\n'+ch(b'IHDR',struct.pack('>IIBBBBB',8,8,8,6,0,0,0))+ch(b'IDAT',zlib.compress(raw))+ch(b'IEND',b''))
png('Demo/Assets.xcassets/Pic.imageset/pic.png'); png('Demo/Assets.xcassets/AppIcon.appiconset/icon.png')
EOP
echo '{"images":[{"idiom":"universal","filename":"pic.png","scale":"1x"}],"info":{"version":1,"author":"x"}}' > Demo/Assets.xcassets/Pic.imageset/Contents.json
echo '{"images":[{"idiom":"universal","filename":"icon.png","size":"1024x1024","platform":"ios"}],"info":{"version":1,"author":"x"}}' > Demo/Assets.xcassets/AppIcon.appiconset/Contents.json
cat > Demo/Main.storyboard <<'EOP'
<?xml version="1.0" encoding="UTF-8"?><document type="com.apple.InterfaceBuilder3.CocoaTouch.Storyboard.XIB" version="3.0"><scenes/></document>
EOP
cat > project.yml <<'EOP'
name: Demo
options: {bundleIdPrefix: com.example}
targets:
  Demo:
    type: application
    platform: iOS
    deploymentTarget: "15.0"
    sources: [Demo]
    info: {path: Demo/Info.plist, properties: {UIMainStoryboardFile: Main, CFBundleDisplayName: Demo}}
    settings: {base: {PRODUCT_BUNDLE_IDENTIFIER: com.example.demo, GCC_PREPROCESSOR_DEFINITIONS: ["ANSWER=42"], CODE_SIGNING_ALLOWED: NO}}
EOP
xcodegen
ls; cd $O/proj && (zip -qry ../demo-project.zip repo-main) ; cd $ROOT
echo "=== swiftc-build projtest harness (macOS)"
cd app && swiftc -O Sources/ZipArchive.swift Sources/IPAPackager.swift Sources/ProjectPlan.swift Sources/ProjectBuilder.swift Sources/HeaderAliases.swift Tests/proj/main.swift -o $O/projtest 2>&1 | grep -v warning | head -30 || true; cd $ROOT
echo "=== run from unzipped GitHub-style zip"
mkdir -p $O/ex && unzip -q $O/demo-project.zip -d $O/ex
$O/projtest $O/ex $ROOT/out-mac/odcc-test $SUB $RES 18.5 $O/Demo.ipa $O/work
unzip -tq $O/Demo.ipa; unzip -Z1 $O/Demo.ipa; mkdir -p $O/chk && (cd $O/chk && unzip -qo ../Demo.ipa && plutil -p Payload/*/Info.plist | head -30; file Payload/*/Demo; otool -L Payload/*/Demo | head -8; strings Payload/*/Demo | grep -c 'multi-file')
echo "=== fallback (no xcodeproj): delete xcodeproj and rerun"
rm -rf $O/ex/repo-main/Demo/Demo.xcodeproj
$O/projtest $O/ex $ROOT/out-mac/odcc-test $SUB $RES 18.5 $O/Demo2.ipa $O/work2 2>&1 | tail -15 || true
rm -rf $O/x $O/sdk.zip $O/chk $O/work $O/work2 $O/ex
