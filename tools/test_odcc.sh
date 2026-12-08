#!/bin/bash
set -euo pipefail
ROOT=$PWD
X=$(ls -d /Applications/Xcode_16.4.app 2>/dev/null); sudo xcode-select -s "$X"
chmod +x out-mac/odcc-test; file out-mac/odcc-test
XSDK=$(realpath $(xcrun --sdk iphoneos --show-sdk-path)); echo "Xcode SDK: $XSDK"
RES=$ROOT/out-mac/clang-resource; ls $RES/include | head -5
O=$ROOT/testout; mkdir -p $O
echo "=== 1. build the SDK subset exactly as the app bundles it"
bash tools/build_sdk.sh $RES/include $O/sdk.zip
mkdir -p $O/x && (cd $O/x && unzip -q ../sdk.zip && ls)
SUB=$O/x/iPhoneOS.sdk; RES2=$O/x/clang
echo "subset tbd files: $(find $SUB -name '*.tbd' | wc -l)  headers: $(find $SUB -name '*.h' | wc -l)"
T=$ROOT/out-mac/odcc-test
echo "=== 2. odcc-test cc: ObjC UIKit against SDK SUBSET"
/usr/bin/time -l $T cc -target arm64-apple-ios15.0 -isysroot $SUB -resource-dir $RES2 -fobjc-arc -O1 -c samples/main.m -o $O/main.o 2>&1 | grep -E 'odcc rc|error|warning|maximum resident|real' || true
ls -la $O/main.o; file $O/main.o
echo "=== 3. odcc-test ld (lld Mach-O) against SUBSET"
/usr/bin/time -l $T ld -arch arm64 -platform_version ios 15.0 18.5 -syslibroot $SUB -o $O/App $O/main.o -lSystem -lobjc -lc++ -framework Foundation -framework UIKit -framework CoreGraphics -framework QuartzCore 2>&1 | grep -E 'odcc rc|error|warning|maximum resident|real|undefined' || true
ls -la $O/App; file $O/App; lipo -info $O/App; vtool -show-build $O/App; otool -L $O/App
codesign -dv $O/App 2>&1 | head -5 || true
echo "=== 4. reference: Apple clang + Apple ld on same source"
xcrun --sdk iphoneos clang -target arm64-apple-ios15.0 -isysroot $XSDK -fobjc-arc -O1 -framework Foundation -framework UIKit -framework CoreGraphics -framework QuartzCore samples/main.m -o $O/App.apple
otool -L $O/App.apple | tail -n +2 | awk '{print $1}' | sort > $O/apple.libs
otool -L $O/App | tail -n +2 | awk '{print $1}' | sort > $O/odcc.libs
echo "--- diff of linked dylibs (empty = identical)"; diff $O/apple.libs $O/odcc.libs && echo IDENTICAL
echo "--- ObjC class/methods sections"; otool -ov $O/App | grep -E 'name 0x|AppDelegate' | head -12
echo "=== 5. C + C++ checks"
$T cc -target arm64-apple-ios15.0 -isysroot $SUB -resource-dir $RES2 -O2 -c samples/hello.c -o $O/hello.o 2>&1 | tail -2
$T ld -arch arm64 -platform_version ios 15.0 18.5 -syslibroot $SUB -o $O/hello $O/hello.o -lSystem 2>&1 | tail -2
file $O/hello
echo '#include <vector>
#include <string>
int f(){ std::vector<std::string> v{"a","b"}; return (int)v.size(); } int main(){return f();}' > $O/t.cpp
$T cc -target arm64-apple-ios15.0 -isysroot $SUB -resource-dir $RES2 -std=gnu++17 -stdlib=libc++ -c $O/t.cpp -o $O/t.o 2>&1 | tail -3; ls -la $O/t.o
echo "=== 6. package as IPA and validate"
mkdir -p $O/pkg/Payload/Hello.app && cp $O/App $O/pkg/Payload/Hello.app/Hello
cat > $O/pkg/Payload/Hello.app/Info.plist <<'EOP'
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>CFBundleExecutable</key><string>Hello</string><key>CFBundleIdentifier</key><string>com.example.hello</string><key>CFBundleName</key><string>Hello</string><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleVersion</key><string>1</string><key>CFBundleShortVersionString</key><string>1.0</string><key>MinimumOSVersion</key><string>15.0</string><key>UIDeviceFamily</key><array><integer>1</integer></array><key>UILaunchScreen</key><dict/></dict></plist>
EOP
(cd $O/pkg && zip -qry -X ../odcc-sample.ipa Payload) && unzip -tq $O/odcc-sample.ipa && ls -la $O/odcc-sample.ipa
rm -rf $O/x $O/sdk.zip
