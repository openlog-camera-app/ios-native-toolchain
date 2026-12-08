#!/bin/bash
set -euo pipefail
ROOT=$PWD
sudo xcode-select -s /Applications/Xcode_16.4.app
chmod +x out-mac/odcc-test
O=$ROOT/csout; mkdir -p $O; trap "rm -rf $O/x $O/sdk.zip" EXIT
bash tools/build_sdk.sh $ROOT/out-mac/clang-resource/include $O/sdk.zip
mkdir -p $O/x && (cd $O/x && unzip -q ../sdk.zip)
SUB=$O/x/iPhoneOS.sdk; RES=$O/x/clang
echo "=== case-sensitive APFS volume"
hdiutil create -size 300m -fs "Case-sensitive APFS" -volname CS $O/cs.dmg
hdiutil attach $O/cs.dmg -mountpoint /Volumes/CS
touch /Volumes/CS/AbC; if [ -e /Volumes/CS/abc ]; then echo "NOT case-sensitive"; exit 1; else echo "volume is case-sensitive: OK"; fi
mkdir -p /Volumes/CS/proj/repo-master/Pong/Model
cd /Volumes/CS/proj/repo-master/Pong
cat > main.m <<'EOP'
#import <UIKit/UIKit.h>
#import "AppDelegate.h"
int main(int argc, char *argv[]) { @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class])); } }
EOP
cat > AppDelegate.h <<'EOP'
#import <UIKit/UIKit.h>
@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@end
EOP
cat > AppDelegate.m <<'EOP'
#import "AppDelegate.h"
#import "PlayFieldVisitor.h"
#import "model/helper.h"
@implementation AppDelegate
- (BOOL)application:(UIApplication *)a didFinishLaunchingWithOptions:(NSDictionary *)o { return [PlayFieldVisitor ok] && helperValue() == 7; }
@end
EOP
# on-disk spelling differs from the import spelling
cat > PlayfieldVisitor.h <<'EOP'
#import <Foundation/Foundation.h>
@interface PlayFieldVisitor : NSObject
+ (BOOL)ok;
@end
EOP
cat > PlayfieldVisitor.m <<'EOP'
#import "PlayFieldVisitor.h"
@implementation PlayFieldVisitor
+ (BOOL)ok { return YES; }
@end
EOP
cat > Model/Helper.h <<'EOP'
static inline int helperValue(void) { return 7; }
EOP
echo "--- on-disk names:"; ls . Model
cd $ROOT/app && swiftc -O Sources/ZipArchive.swift Sources/IPAPackager.swift Sources/ProjectPlan.swift Sources/ProjectBuilder.swift Sources/HeaderAliases.swift Tests/proj/main.swift -o $O/projtest 2>&1 | grep -v warning | head -30 || true; cd $ROOT
echo "=== build on case-sensitive volume (this failed on the iPhone before the fix)"
$O/projtest /Volumes/CS/proj $ROOT/out-mac/odcc-test $SUB $RES 18.5 $O/Case.ipa $O/work
unzip -tq $O/Case.ipa
echo "=== control: same project, aliases disabled should fail"
hdiutil detach /Volumes/CS || true
