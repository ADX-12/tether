#!/bin/bash
# Builds and signs dist/Tether.app and its update package. Set SIGN_ID to a "Developer ID Application" identity to sign with it instead of ad hoc.
set -euo pipefail
cd "$(dirname "$0")/.."
prop() { sed -n "s/^$1=//p" ../version.properties; }
# Both processor types, joined into one universal app. Separate folders, because SwiftPM mixes them up in a shared one.
for arch in arm64 x86_64; do
  swift build -c release --product Tether --triple $arch-apple-macosx14.0 --scratch-path .build/$arch
done
app=../dist/Tether.app
rm -rf "$app"; mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
lipo -create .build/{arm64,x86_64}/release/Tether -output "$app/Contents/MacOS/Tether"
cp Resources/Info.plist "$app/Contents/"
stamp() { plutil -replace "$1" -string "$2" "$app/Contents/Info.plist"; }
stamp CFBundleShortVersionString "$(prop version)"; stamp CFBundleVersion "$(prop code)"
stamp TetherPublished "$(prop date)"; stamp TetherNews "$(prop news)"
if [ ! -f Resources/AppIcon.icns ]; then
  t=$(mktemp -d); mkdir "$t/AppIcon.iconset"
  swift scripts/icon.swift "$t/AppIcon.iconset"
  iconutil -c icns "$t/AppIcon.iconset" -o Resources/AppIcon.icns; rm -r "$t"
fi
cp Resources/AppIcon.icns "$app/Contents/Resources/"
# Finder's Share menu and Quick Actions. Both run the same code; only Info.plist differs.
bin=.build/share; mkdir -p $bin
for arch in arm64 x86_64; do
  swiftc -O -parse-as-library -application-extension -module-name TetherShare -target $arch-apple-macosx14.0 \
    -Xlinker -e -Xlinker _NSExtensionMain Extension/Share.swift -o $bin/$arch
done
for kind in Share Action; do
  x="$app/Contents/PlugIns/Tether$kind.appex"; mkdir -p "$x/Contents/MacOS" "$x/Contents/Resources"
  lipo -create $bin/arm64 $bin/x86_64 -output "$x/Contents/MacOS/TetherShare"
  cp Extension/$kind.plist "$x/Contents/Info.plist"; cp Resources/AppIcon.icns "$x/Contents/Resources/"
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $(prop version)" -c "Set :CFBundleVersion $(prop code)" "$x/Contents/Info.plist"
  codesign --force --options runtime --entitlements Extension/Share.entitlements --sign "${SIGN_ID:--}" "$x"
done
# Installs updates. Not sandboxed, unlike the app.
x="$app/Contents/XPCServices/Updater.xpc"; mkdir -p "$x/Contents/MacOS"
for arch in arm64 x86_64; do
  swiftc -O -module-name Updater -target $arch-apple-macosx14.0 Updater/main.swift Sources/TetherCore/UpdatePackage.swift -o $bin/updater-$arch
done
lipo -create $bin/updater-{arm64,x86_64} -output "$x/Contents/MacOS/Updater"; cp Updater/Info.plist "$x/Contents/"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $(prop version)" -c "Set :CFBundleVersion $(prop code)" "$x/Contents/Info.plist"
codesign --force --options runtime --sign "${SIGN_ID:--}" "$x"
codesign --force --options runtime --entitlements Resources/Tether.entitlements --sign "${SIGN_ID:--}" "$app"
codesign --verify --strict "$app"
ditto -c -k --keepParent "$app" ../dist/Tether-mac.zip
scripts/sign-update.sh
echo "Built $(cd "$app" && pwd)"
