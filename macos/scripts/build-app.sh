#!/bin/bash
# Builds dist/Tether.app. Set SIGN_ID to a "Developer ID Application" identity to sign with it instead of ad hoc.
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
stamp() { /usr/libexec/PlistBuddy -c "Set :$1 $2" "$app/Contents/Info.plist"; }
stamp CFBundleShortVersionString "$(prop version)"; stamp CFBundleVersion "$(prop code)"
stamp TetherPublished "$(prop date)"; stamp TetherNews "$(prop news)"
if [ ! -f Resources/AppIcon.icns ]; then
  t=$(mktemp -d); mkdir "$t/AppIcon.iconset"
  swift scripts/icon.swift "$t/AppIcon.iconset"
  iconutil -c icns "$t/AppIcon.iconset" -o Resources/AppIcon.icns; rm -r "$t"
fi
cp Resources/AppIcon.icns "$app/Contents/Resources/"
codesign --force --options runtime --entitlements Resources/Tether.entitlements --sign "${SIGN_ID:--}" "$app"
codesign --verify --strict "$app"
ditto -c -k --keepParent "$app" ../dist/Tether-mac.zip
echo "Built $(cd "$app" && pwd)"
