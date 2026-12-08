#!/bin/bash
# Stage-3 probe on macOS CI: can Swift for iOS be compiled against the SDK SUBSET and linked by our lld?
# Uses Xcode's own swift-frontend (NOT our build) just to measure the recipe, sizes, time, memory.
set -uo pipefail
ROOT=$PWD
sudo xcode-select -s /Applications/Xcode_16.4.app
swift --version 2>&1 | head -2
SDK=$(realpath $(xcrun --sdk iphoneos --show-sdk-path))
O=$ROOT/testout; mkdir -p $O
echo "=== SDK swift facts"
du -sh $SDK/usr/lib/swift 2>&1
echo "swiftinterface files: $(find $SDK -name '*.swiftinterface' | wc -l)  swiftmodule dirs: $(find $SDK -name '*.swiftmodule' -type d | wc -l)  swiftmodule files: $(find $SDK -name '*.swiftmodule' -type f | wc -l)"
du -sh $SDK/System/Library/Frameworks 2>&1
(cd $SDK/System/Library/Frameworks && du -sk */Modules 2>/dev/null | sort -rn | head -5)
ls $SDK/usr/lib/swift | head -40
echo "=== build subset v2 = headers+tbd+swift modules"
RES=$ROOT/out-mac/clang-resource
bash tools/build_sdk.sh $RES/include $O/sdk.zip >/dev/null
mkdir -p $O/x && (cd $O/x && unzip -q ../sdk.zip)
SUB=$O/x/iPhoneOS.sdk
mkdir -p $SUB/usr/lib && cp -R $SDK/usr/lib/swift $SUB/usr/lib/
for S in $SDK/System/Library/Frameworks/*.framework; do
  f=$(basename $S); [ -d $S/Modules ] && cp -R $S/Modules $SUB/System/Library/Frameworks/$f/
done
du -sh $SUB
echo "=== A. swiftc (Apple's) against the SUBSET, time + memory"
cat > $O/ts.sh <<'EOS'
EOS
/usr/bin/time -l swiftc -sdk $SUB -target arm64-apple-ios15.0 -parse-as-library -O -module-name HelloSwift -c samples/hello.swift -o $O/hello_swift.o 2>&1 | grep -E 'error|warning: |maximum resident|real|Cannot|cannot' | head -20
ls -la $O/hello_swift.o; file $O/hello_swift.o
echo "=== B. the frontend command line swiftc uses"
swiftc -### -sdk $SUB -target arm64-apple-ios15.0 -parse-as-library -O -module-name HelloSwift -c samples/hello.swift -o $O/hello_swift.o 2>&1 | head -3 | cut -c1-1500
echo "=== C. link with OUR lld (odcc-test ld)"
FE0=$(xcrun -f swift-frontend); TCL=$(dirname $FE0)/../lib/swift/iphoneos; ls -la $TCL | head -20
chmod +x out-mac/odcc-test
out-mac/odcc-test ld -arch arm64 -platform_version ios 15.0 18.5 -syslibroot $SUB -o $O/HelloSwift $O/hello_swift.o -lSystem -lobjc -L$SUB/usr/lib/swift -rpath /usr/lib/swift -framework Foundation -framework UIKit -lswiftCore -L$TCL -lswiftCompatibility56 -lswiftCompatibilityPacks -lswiftCompatibilityConcurrency 2>&1 | tail -15
file $O/HelloSwift; otool -L $O/HelloSwift | head -20; vtool -show-build $O/HelloSwift | head -8
echo "=== D. swift-frontend binary facts (what we would have to cross-build)"
FE=$(xcrun -f swift-frontend); ls -la $FE; otool -L $FE | head -12
find $(dirname $FE)/../lib -maxdepth 1 | head -20
rm -rf $O/x $O/sdk.zip
