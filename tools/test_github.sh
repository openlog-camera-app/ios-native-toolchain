#!/bin/bash
set -euo pipefail
ROOT=$PWD; URL=${1:-https://github.com/openlog-camera-app/sample-objc-app}
sudo xcode-select -s /Applications/Xcode_16.4.app
chmod +x out-mac/odcc-test
O=$ROOT/ghout; mkdir -p $O; trap "rm -rf $O/x $O/sdk.zip" EXIT
bash tools/build_sdk.sh $ROOT/out-mac/clang-resource/include $O/sdk.zip
mkdir -p $O/x && (cd $O/x && unzip -q ../sdk.zip)
SUB=$O/x/iPhoneOS.sdk; RES=$O/x/clang
cd app && swiftc -O Sources/ZipArchive.swift Sources/IPAPackager.swift Sources/ProjectPlan.swift Sources/ProjectBuilder.swift Sources/HeaderAliases.swift Sources/ProjectImport.swift Tests/proj/main.swift -o $O/projtest 2>&1 | grep -v warning | head -30 || true; cd $ROOT
# same URL rule as the app (ProjectImport.githubZipURLs): main branch codeload zip
OWNER_REPO=${URL#https://github.com/}
curl -fL -o $O/repo.zip "https://codeload.github.com/$OWNER_REPO/zip/refs/heads/main"
mkdir -p $O/ex && unzip -q $O/repo.zip -d $O/ex; ls $O/ex
$O/projtest $O/ex $ROOT/out-mac/odcc-test $SUB $RES 18.5 $O/Sample.ipa $O/work
unzip -tq $O/Sample.ipa; unzip -Z1 $O/Sample.ipa; mkdir -p $O/chk && (cd $O/chk && unzip -qo ../Sample.ipa && file Payload/*/Sample && plutil -p Payload/*/Info.plist | grep -E 'Bundle(Identifier|Executable|DisplayName)|Icon|Minimum')
rm -rf $O/chk $O/work $O/ex $O/repo.zip
