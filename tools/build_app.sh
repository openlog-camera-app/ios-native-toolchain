#!/bin/bash
set -euo pipefail
ROOT=$PWD
# The pin used to be "Xcode_16.4.app if present, otherwise the newest", silently. The newest Xcode is a
# different Swift frontend, which changes what a module is emitted with and makes the serialization tag
# a claim rather than a fact. Keep the pin, and say out loud when it is not the pinned one.
X=${XCODE_APP:-/Applications/Xcode_16.4.app}
if [ ! -d "$X" ]; then
  # Two traps here, both of which ended the script silently under `set -euo pipefail` before it printed anything:
  # the glob was Xcode_*.app, which matches nothing on an image whose app is Xcode-27.2.app, and a failing
  # pipeline in a command substitution is fatal under pipefail. Say which Xcode was picked, and never leave X empty.
  X=$(ls -d /Applications/Xcode*.app 2>/dev/null | sort | tail -1 || true)
  [ -n "$X" ] || X=/Applications/Xcode.app
  echo "WARN ${XCODE_APP:-/Applications/Xcode_16.4.app} is not installed; falling back to $X"
  [ -d "$X" ] || { echo "FATAL no Xcode under /Applications"; exit 1; }
fi
if [ -z "$X" ] || [ ! -d "$X" ]; then echo "FATAL no Xcode under /Applications"; exit 1; fi
sudo xcode-select -s "$X"; xcodebuild -version; xcodebuild -version
which xcodegen || brew install xcodegen
mkdir -p outapp
cd app
echo "== macOS self-test of zip/IPA writer"
# Dependency detector: compile it and run it against the fixture manifest, so the counts it produces are
# checked on every build rather than only that it compiles.
mkdir -p /tmp/zt
swiftc -O Sources/ManifestBranches.swift Sources/PackageManifest.swift Tests/manifest/main.swift -o /tmp/zt/manifesttest
/tmp/zt/manifesttest Tests/fixtures/deps
swiftc -O Sources/ManifestBranches.swift Sources/PackageManifest.swift Tests/targetscan/main.swift -o /tmp/zt/targetscantest
/tmp/zt/targetscantest
swiftc -O Sources/Submodules.swift Sources/Retry.swift Sources/DependencyResolver.swift Sources/ManifestBranches.swift Sources/PackageManifest.swift Sources/ZipArchive.swift Tests/submodules/main.swift -o /tmp/zt/submoduletest
/tmp/zt/submoduletest
swiftc -O Sources/Retry.swift Sources/BinaryTargets.swift Sources/ZipArchive.swift Tests/binarytargets/main.swift -o /tmp/zt/binarytargettest
/tmp/zt/binarytargettest /tmp/zt/bt | tail -22
swiftc -O Sources/ManifestBranches.swift Sources/PackageManifest.swift Sources/ResourceBundles.swift Sources/ZipArchive.swift Sources/IPAPackager.swift Tests/resources/main.swift -o /tmp/zt/resourcetest
/tmp/zt/resourcetest /tmp/zt/res
swiftc -O Sources/AppExtensions.swift Sources/IPAPackager.swift Sources/ZipArchive.swift Tests/extensions/main.swift -o /tmp/zt/exttest
/tmp/zt/exttest /tmp/zt/ext
swiftc -O Sources/Entitlements.swift Tests/entitlements/main.swift -o /tmp/zt/enttest
/tmp/zt/enttest /tmp/zt/ent
swiftc -O Sources/Xcconfig.swift Tests/xcconfig/main.swift -o /tmp/zt/xctest
/tmp/zt/xctest /tmp/zt/xc
swiftc -O Sources/ManifestBranches.swift Tests/branches/main.swift -o /tmp/zt/branchtest
/tmp/zt/branchtest
swiftc -O Sources/Retry.swift Tests/retry/main.swift -o /tmp/zt/retrytest
/tmp/zt/retrytest
swiftc -O Sources/ZipArchive.swift Sources/IPAPackager.swift Tests/main.swift -o /tmp/zt/ziptest
/tmp/zt/ziptest /tmp/zt/work | tail -12
(cd /tmp/zt/work && unzip -tq "Test App.ipa" && unzip -Z "Test App.ipa" | head -8 && plutil -lint extracted/Payload/*/Info.plist)
cp "/tmp/zt/work/Test App.ipa" $ROOT/outapp/ziptest-sample.ipa
cp project.base.yml project.yml
echo "== the app's own entitlements (declared for the signer; CODE_SIGNING_ALLOWED=NO means this build signs nothing)"
grep -A4 'entitlements:' project.yml | head -8
if [ -f $ROOT/out-ios/libodcc.dylib ]; then
  echo "== bundling toolchain"
  FW=Frameworks/odcc.framework; mkdir -p $FW
  cp $ROOT/out-ios/libodcc.dylib $FW/odcc
  install_name_tool -id @rpath/odcc.framework/odcc $FW/odcc
  cat > $FW/Info.plist <<'EOP'
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>odcc</string><key>CFBundleIdentifier</key><string>dev.nativeipa.odcc</string>
<key>CFBundleName</key><string>odcc</string><key>CFBundlePackageType</key><string>FMWK</string><key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string><key>MinimumOSVersion</key><string>15.0</string><key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>
</dict></plist>
EOP
  if [ -f $ROOT/out-swift/lt_out/odswift.framework.zip ]; then
    echo "== bundling odswift.framework"; (cd $PWD/Frameworks && unzip -qo $ROOT/out-swift/lt_out/odswift.framework.zip); ls -la Frameworks/odswift.framework
    HAVE_SWIFT=1
  fi
  # A build that was handed a Swift compiler run and did not find the framework used to carry on and ship an
  # app with no compiler in it, which looks exactly like a successful build. Say so instead.
  if [ "${SWIFT_EXPECTED:-0}" = "1" ] && [ "${HAVE_SWIFT:-0}" != "1" ]; then
    echo "FATAL this build was given a Swift compiler run but out-swift/lt_out/odswift.framework.zip is not here; the app would ship with no Swift compiler"
    exit 1
  fi
  HF=""
  for C in $ROOT/out-host/swift-frontend $ROOT/out-host/bin/swift-frontend; do
    if [ -x "$C" ]; then HF=$C; break; fi
  done
  PM=""
  if [ -d "$ROOT/out-mods" ]; then PM=$ROOT/out-mods; HF=""; fi
  if [ -z "$PM" ] && [ -z "$HF" ] && [ "${NO_MODULES:-0}" != "1" ]; then HF=xcode; fi
  # The module emitter does not have to be the Xcode that supplies the SDK. Xcode 26's SDK has no arm64 Swift
  # interfaces, so the subset must come from 16.4, while Apple's 6.2.4 frontend in Xcode 26.3 is the only 6.2.4
  # compiler we can run on a runner. MODULE_EMITTER names that frontend explicitly.
  if [ -n "${MODULE_EMITTER:-}" ]; then
    [ -x "$MODULE_EMITTER" ] || { echo "FATAL MODULE_EMITTER '$MODULE_EMITTER' is not an executable file"; exit 1; }
    HF=$MODULE_EMITTER
    echo "== module emitter pinned to $HF"
  fi
  if [ -n "$HF" ]; then echo "== module emitter: $HF"; else echo "== module emission disabled: sdk.zip ships interfaces only"; fi
  # A machine without Xcode 26 (Codemagic's images ship 27.x only) cannot build the subset, but the subset is an
  # input, not a product of this build: it is Xcode 26.3's own prebuilt modules plus Apple's interfaces, unchanged
  # by anything in this repo. PREBUILT_SDK_ZIP takes it as given, and says so, rather than silently building a
  # different subset from a different Xcode.
  if [ -n "${PREBUILT_SDK_ZIP:-}" ]; then
    [ -f "$PREBUILT_SDK_ZIP" ] || { echo "FATAL PREBUILT_SDK_ZIP '$PREBUILT_SDK_ZIP' is not a file"; exit 1; }
    cp "$PREBUILT_SDK_ZIP" "$PWD/sdk.zip"
    echo "== sdk.zip taken as given from $PREBUILT_SDK_ZIP ($(wc -c < sdk.zip | tr -d ' ') bytes)"
    # grep -q closes the pipe on the first match, unzip then dies of SIGPIPE, and pipefail turns that into a
    # failed pipeline even though the match succeeded. List once into a file and grep the file.
    unzip -l sdk.zip > "$PWD/sdkzip-list.txt" 2>&1 || { echo "FATAL sdk.zip is not a readable zip"; exit 1; }
    grep -q 'binmods/' sdkzip-list.txt || { echo "FATAL the prebuilt sdk.zip carries no binmods directory"; exit 1; }
    grep -q 'ifaces/' sdkzip-list.txt || { echo "FATAL the prebuilt sdk.zip carries no ifaces directory"; exit 1; }
    echo "== sdk.zip carries binmods and ifaces"
    HF=""
  elif [ "${SDK26:-0}" = "1" ]; then
    # Xcode 26's iOS SDK ships the Swift stdlib as arm64e binary modules with no interfaces, and its 6.2.4
    # frontend is the compiler the app runs. Build the subset the way Apple ships it instead of lifting
    # 16.4 interfaces under 26.3 modules: that mix is what made every compile rebuild the interface.
    X26=${SDK26_XCODE:-/Applications/Xcode_26.3.app}
    echo "== subset from $X26 (prebuilt modules, binmods, no interfaces)"
    bash $ROOT/tools/build_subset26.sh "$X26" "$PWD/sdk.zip" || { echo "FATAL build_subset26.sh failed"; exit 1; }
    HF=""
  else
    bash $ROOT/tools/build_sdk.sh "$ROOT/out-ios/clang-resource/include" "$PWD/sdk.zip" "${HF:-}" "${PM:-}"
  fi
  # The shipped module cache, built from the sdk.zip that was just made, with the same relative paths the app
  # uses. It is bundled into the app below; if this fails the app simply builds the modules on device.
  if [ -n "$HF" ]; then
    bash $ROOT/tools/build_shipped_cache.sh "$PWD/sdk.zip" "$HF" "$ROOT/odmodcache.zip" Foundation UIKit \
      || { echo "== shipped cache not produced; the app will build the SDK's modules on device"; rm -f "$ROOT/odmodcache.zip"; }
  fi
  # A zero-module sdk.zip is indistinguishable from a deliberate interfaces-only build once it is
  # zipped, so check the archive itself whenever modules were requested.
  if [ -n "${PM:-}" ] || [ -n "${HF:-}" ]; then
    ZMODS=$(unzip -l sdk.zip | grep -c -- "-apple-ios.swiftmodule" || true)
    echo "modules inside sdk.zip: $ZMODS"
    if [ "${ZMODS:-0}" -eq 0 ]; then echo "FATAL modules were requested but sdk.zip carries none"; exit 1; fi
  fi
  cat >> project.yml <<'EOP'
    dependencies:
      - framework: Frameworks/odcc.framework
        embed: true
        codeSign: false
        link: false
EOP
  [ "${HAVE_SWIFT:-0}" = 1 ] && cat >> project.yml <<'EOP'
      - framework: Frameworks/odswift.framework
        embed: true
        codeSign: false
        link: false
EOP
  cat >> project.yml <<'EOP'
    sources:
      - path: Sources
      - path: sdk.zip
        buildPhase: resources
EOP
  # replace the base 'sources' block (python keeps yaml valid)
  python3 - <<'EOP'
import re
s=open('project.yml').read()
first=s.index("    sources:\n      - path: Sources\n    info:")
s=s[:first]+"    info:"+s[first+len("    sources:\n      - path: Sources\n    info:"):]
open('project.yml','w').write(s)
EOP
fi
xcodegen generate
xcodebuild -project NativeIPA.xcodeproj -scheme NativeIPA -configuration Release -sdk iphoneos -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" ARCHS=arm64 ONLY_ACTIVE_ARCH=NO build
APP=build/Build/Products/Release-iphoneos/NativeIPA.app
ls -la $APP; ls -la $APP/Frameworks 2>/dev/null || true
# The shipped module cache, when CI produced one: it goes inside the app bundle so the first build on an install
# does not have to build the SDK's modules. Absent, the app builds them on device as before.
if [ -f "$ROOT/odmodcache.zip" ]; then
  cp "$ROOT/odmodcache.zip" "$APP/odmodcache.zip"
  echo "== shipped module cache bundled: $(ls -l "$APP/odmodcache.zip" | awk '{print $5}') bytes"
else
  echo "== no odmodcache.zip; the app will build the SDK's modules on device"
fi
mkdir -p ipa/Payload && cp -R $APP ipa/Payload/ && (cd ipa && zip -qry -X $ROOT/outapp/NativeIPA.ipa Payload)
unzip -tq $ROOT/outapp/NativeIPA.ipa; ls -la $ROOT/outapp
# Ship the link map with the build: it resolves any device crash offset to a symbol.
if [ -f $ROOT/out-swift/lt_out/odswift.map ]; then cp $ROOT/out-swift/lt_out/odswift.map $ROOT/outapp/odswift.map; echo "map: $(wc -l < $ROOT/outapp/odswift.map) lines"; else echo "no odswift.map in the lt artifact"; fi
file $APP/NativeIPA; vtool -show-build $APP/NativeIPA | head -8
