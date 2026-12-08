#!/bin/bash
set -euo pipefail
which xcodegen || brew install xcodegen
P=$PWD/sample-out/Sample; mkdir -p $P/Sources/Model $P/Sources/Assets.xcassets/AppIcon.appiconset $P/Sources/Assets.xcassets/Dot.imageset; cd $P
cat > Sources/main.m <<'EOP'
#import <UIKit/UIKit.h>
#import "AppDelegate.h"
int main(int argc, char *argv[]) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class])); }
}
EOP
cat > Sources/AppDelegate.h <<'EOP'
#import <UIKit/UIKit.h>
@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@end
EOP
cat > Sources/AppDelegate.m <<'EOP'
#import "AppDelegate.h"
#import "RootViewController.h"
@implementation AppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [RootViewController new];
    [self.window makeKeyAndVisible];
    return YES;
}
@end
EOP
cat > Sources/Model/Counter.h <<'EOP'
#import <Foundation/Foundation.h>
@interface Counter : NSObject
@property (nonatomic, readonly) NSInteger value;
- (NSInteger)increment;
- (NSString *)message;
@end
EOP
cat > Sources/Model/Counter.m <<'EOP'
#import "Counter.h"
@implementation Counter
- (NSInteger)increment { return ++_value; }
- (NSString *)message {
    if (_value == 0) return @"Tap the button";
    return [NSString stringWithFormat:@"Taps: %ld", (long)_value];
}
@end
EOP
cat > Sources/RootViewController.h <<'EOP'
#import <UIKit/UIKit.h>
@interface RootViewController : UIViewController
@end
EOP
cat > Sources/RootViewController.m <<'EOP'
#import "RootViewController.h"
#import "Model/Counter.h"
@interface RootViewController ()
@property (strong) Counter *counter;
@property (strong) UILabel *label;
@end
@implementation RootViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.counter = [Counter new];
    self.view.backgroundColor = [UIColor colorWithRed:0.10 green:0.45 blue:0.85 alpha:1];
    UILabel *title = [[UILabel alloc] init];
    title.text = @"Built on an iPhone";
    title.font = [UIFont boldSystemFontOfSize:30];
    title.textColor = UIColor.whiteColor;
    self.label = [[UILabel alloc] init];
    self.label.text = [self.counter message];
    self.label.font = [UIFont systemFontOfSize:22];
    self.label.textColor = UIColor.whiteColor;
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:@"Tap me" forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:24];
    b.backgroundColor = UIColor.whiteColor;
    b.layer.cornerRadius = 12;
    [b addTarget:self action:@selector(tapped) forControlEvents:UIControlEventTouchUpInside];
    UIImageView *dot = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"Dot"]];
    dot.contentMode = UIViewContentModeScaleAspectFit;
    UIStackView *s = [[UIStackView alloc] initWithArrangedSubviews:@[title, dot, self.label, b]];
    s.axis = UILayoutConstraintAxisVertical; s.spacing = 20; s.alignment = UIStackViewAlignmentCenter;
    s.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:s];
    [NSLayoutConstraint activateConstraints:@[
        [s.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [s.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [b.widthAnchor constraintEqualToConstant:180], [b.heightAnchor constraintEqualToConstant:52],
        [dot.widthAnchor constraintEqualToConstant:64], [dot.heightAnchor constraintEqualToConstant:64]]];
}
- (void)tapped { [self.counter increment]; self.label.text = [self.counter message]; }
@end
EOP
python3 - <<'EOP'
import struct,zlib
def png(path,n,rgb):
    raw=b''
    for y in range(n):
        row=b'\x00'
        for x in range(n):
            d=((x-n/2)**2+(y-n/2)**2)**.5
            row+=bytes(rgb)+b'\xff' if d<n*0.42 else bytes([20,60,140,255]) if n>200 else bytes([0,0,0,0])
        raw+=row
    def ch(t,d): c=struct.pack('>I',len(d))+t+d; return c+struct.pack('>I',zlib.crc32(t+d)&0xffffffff)
    open(path,'wb').write(b'\x89PNG\r\n\x1a\n'+ch(b'IHDR',struct.pack('>IIBBBBB',n,n,8,6,0,0,0))+ch(b'IDAT',zlib.compress(raw))+ch(b'IEND',b''))
png('Sources/Assets.xcassets/AppIcon.appiconset/icon.png',1024,(255,200,40))
png('Sources/Assets.xcassets/Dot.imageset/dot.png',128,(255,200,40))
EOP
echo '{"images":[{"idiom":"universal","filename":"icon.png","size":"1024x1024","platform":"ios"}],"info":{"version":1,"author":"xcode"}}' > Sources/Assets.xcassets/AppIcon.appiconset/Contents.json
echo '{"images":[{"idiom":"universal","filename":"dot.png","scale":"1x"}],"info":{"version":1,"author":"xcode"}}' > Sources/Assets.xcassets/Dot.imageset/Contents.json
cat > project.yml <<'EOP'
name: Sample
options: {bundleIdPrefix: dev.openlog}
targets:
  Sample:
    type: application
    platform: iOS
    deploymentTarget: "15.0"
    sources: [Sources]
    info: {path: Sources/Info.plist, properties: {CFBundleDisplayName: Sample ObjC, UILaunchScreen: {}}}
    settings: {base: {PRODUCT_BUNDLE_IDENTIFIER: dev.openlog.sampleobjc, CODE_SIGNING_ALLOWED: NO}}
EOP
cat > README.md <<'EOP'
# Sample ObjC app

Small UIKit app (Objective-C, UI built in code, asset catalog with an icon). Test project for the Native IPA on-device builder. Original code, no Apple SDK files.
Expected: blue screen, title "Built on an iPhone", a yellow dot, and a "Tap me" button that counts taps.
EOP
printf 'DerivedData/\nbuild/\n' > .gitignore
xcodegen
find . -type f | sort
