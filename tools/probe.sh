set +e
echo "== machine"; sysctl hw.ncpu hw.memsize; df -h / | tail -1; uname -m
echo "== xcode"; ls -d /Applications/Xcode*
X=$(ls -d /Applications/Xcode_16.4.app 2>/dev/null || ls -d /Applications/Xcode_*.app | sort -V | tail -1); sudo xcode-select -s "$X"; xcodebuild -version
SDK=$(xcrun --sdk iphoneos --show-sdk-path); echo SDK=$SDK
echo "== sdk size"; du -sh $SDK; du -sh $SDK/usr/include $SDK/usr/lib $SDK/System/Library/Frameworks 2>&1
echo "== tbd count"; find $SDK -name '*.tbd' | wc -l; find $SDK/System/Library/Frameworks -maxdepth 1 -name '*.framework' | wc -l
ls $SDK/usr/lib | head -30
echo "== tools"; cmake --version | head -1; ninja --version; ccache --version | head -1; which brew
echo "== availability"; grep -rn "define __IOS_PROHIBITED" $SDK/usr/include | head
grep -n "fork" $SDK/usr/include/unistd.h | head -5
echo "== clang"; clang --version; ls $(dirname $(xcrun -f clang))/../lib/clang/*/include | head -5
echo "== probe fork prelude"
cat > /tmp/p.c <<'EOC'
#include <unistd.h>
#include <stdlib.h>
int main(){ pid_t p = fork(); int r = system("true"); return p+r; }
EOC
echo "-- plain:"; clang -target arm64-apple-ios15.0 -isysroot $SDK -c /tmp/p.c -o /tmp/p.o 2>&1 | head -6
cat > /tmp/prelude.h <<'EOC'
#include <Availability.h>
#undef __IOS_PROHIBITED
#define __IOS_PROHIBITED
EOC
echo "-- with prelude:"; clang -target arm64-apple-ios15.0 -isysroot $SDK -include /tmp/prelude.h -c /tmp/p.c -o /tmp/p.o 2>&1 | head -6; ls -la /tmp/p.o
echo "== libSystem tbd"; ls $SDK/usr/lib/libSystem.tbd $SDK/usr/lib/libc++.tbd $SDK/usr/lib/libobjc.tbd; grep -c fork $SDK/usr/lib/libSystem.B.tbd
