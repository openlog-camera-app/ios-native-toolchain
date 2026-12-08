#!/bin/bash
set -uo pipefail
ROOT=$PWD
sudo xcode-select -s /Applications/Xcode_16.4.app
which xcodegen || brew install xcodegen
chmod +x out-mac/odcc-test
O=$ROOT/lgout; mkdir -p $O; trap "rm -rf $O/x $O/sdk.zip" EXIT
bash tools/build_sdk.sh $ROOT/out-mac/clang-resource/include $O/sdk.zip
mkdir -p $O/x && (cd $O/x && unzip -q ../sdk.zip)
SUB=$O/x/iPhoneOS.sdk; RES=$O/x/clang
echo "=== SDK check"; ls $SUB/System/Library/Frameworks | tr '\n' ' ' | cut -c1-600; echo
for f in OpenGLES OpenAL AudioToolbox AVFoundation QuartzCore; do [ -d $SUB/System/Library/Frameworks/$f.framework/Headers ] && echo "headers OK: $f" || echo "headers MISSING: $f"; done
ls $SUB/System/Library/Frameworks/OpenGLES.framework/ 2>&1 | head
echo "=== rotation decls"; grep -rn "rotation;\|rotation:" $SUB/System/Library/Frameworks/*/Headers 2>/dev/null | grep -i "CGVector\|vector" | head; grep -rnE "\(CGVector\) *rotation|CGVector.*rotation" $SUB/System/Library/Frameworks/*/Headers $SUB/usr/include 2>/dev/null | head
cd app && swiftc -O Sources/ZipArchive.swift Sources/IPAPackager.swift Sources/ProjectPlan.swift Sources/ProjectBuilder.swift Sources/HeaderAliases.swift Tests/proj/main.swift -o $O/projtest 2>&1 | grep -v warning | head -40; cd $ROOT
[ -x $O/projtest ] || { echo "PROJTEST BUILD FAILED"; exit 1; }
# --- synthetic: app + static lib target (xcodegen dependency) + OpenGLES use
S=$O/synth; mkdir -p $S/Lib/inc $S/App && cd $S
cat > Lib/inc/Lib.h <<'EOP'
#import <Foundation/Foundation.h>
#import <OpenGLES/ES1/gl.h>
@interface Lib : NSObject
+ (int)answer;
@end
#ifdef __cplusplus
extern "C" {
#endif
int lib_cfunc(void);
#ifdef __cplusplus
}
#endif
EOP
cat > Lib/Lib.m <<'EOP'
#import "Lib.h"
@implementation Lib
+ (int)answer { GLenum e = GL_TRIANGLES; return (int)e + 38; }
@end
EOP
cat > Lib/cpp.mm <<'EOP'
#include <vector>
#import "Lib.h"
int lib_cfunc(void) { std::vector<int> v{1,2,3}; return (int)v.size(); }
EOP
cat > App/main.m <<'EOP'
#import <UIKit/UIKit.h>
#import "Lib.h"
int main(int argc, char *argv[]) { @autoreleasepool { NSLog(@"%d %d", [Lib answer], lib_cfunc()); return 0; } }
EOP
cat > project.yml <<'EOP'
name: SynthApp
options: {bundleIdPrefix: com.synth}
targets:
  SynthApp:
    type: application
    platform: iOS
    deploymentTarget: "9.0"
    sources: [App]
    dependencies:
      - target: SynthLib
      - sdk: OpenGLES.framework
      - sdk: libz.tbd
    info: {path: App/Info.plist, properties: {CFBundleDisplayName: Synth}}
    settings: {base: {PRODUCT_BUNDLE_IDENTIFIER: com.synth.app, CODE_SIGNING_ALLOWED: NO, HEADER_SEARCH_PATHS: ["$(SRCROOT)/Lib/inc"]}}
  SynthLib:
    type: library.static
    platform: iOS
    deploymentTarget: "9.0"
    sources: [Lib]
    settings: {base: {CODE_SIGNING_ALLOWED: NO, CLANG_ENABLE_OBJC_ARC: NO}}
EOP
xcodegen >/dev/null
cd $ROOT
echo "=== SYNTH static-lib dependency target"
$O/projtest $S $ROOT/out-mac/odcc-test $SUB $RES 18.5 $O/Synth.ipa $O/work0 2>&1 | cut -c1-300 | tee $O/synth.out
grep -q "PROJTEST OK" $O/synth.out && echo "SYNTH PASS" || echo "SYNTH FAIL"
# --- real legacy repos
for R in pjvds/iPong RolandasRazma/iLabyrinth; do
  N=$(basename $R)
  echo "=== REPO $R"
  for br in master main; do curl -fsSL -o $O/$N.zip "https://codeload.github.com/$R/zip/refs/heads/$br" && break; done
  rm -rf $O/ex-$N; mkdir -p $O/ex-$N && unzip -q $O/$N.zip -d $O/ex-$N
  $O/projtest $O/ex-$N $ROOT/out-mac/odcc-test $SUB $RES 18.5 $O/$N.ipa $O/work-$N > $O/$N.log 2>&1
  echo "rc=$?"; grep -E "PLAN|target |note:|PROJTEST|compiled|link failed|compile failed|undefined|error:" $O/$N.log | head -40 | cut -c1-300
done
exit 0
