#!/bin/bash
# Builds dist/TinyPXE.app and a zip, for Intel and Apple silicon. Needs Xcode 15.3 or later.
# ARCHS=x86_64 scripts/build-app.sh builds for one architecture only.
set -euo pipefail
cd "$(dirname "$0")/.."
version=$(cat VERSION)
archs=${ARCHS:-x86_64 arm64}
bins=(); jobs=()
for arch in $archs; do
  options=(-c release --arch "$arch" --product TinyPXEApp --scratch-path ".build/$arch")
  swift build "${options[@]}" & jobs+=($!)
  bins+=(".build/$arch/$arch-apple-macosx/release/TinyPXEApp")
done
for job in "${jobs[@]}"; do wait "$job"; done
app=dist/TinyPXE.app
rm -rf "$app" dist/TinyPXE-*.zip
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
lipo -create "${bins[@]}" -output "$app/Contents/MacOS/TinyPXE"
strip -x "$app/Contents/MacOS/TinyPXE"
cp -R BootFiles "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>TinyPXE</string>
<key>CFBundleExecutable</key><string>TinyPXE</string>
<key>CFBundleIdentifier</key><string>io.github.kodekit.tinypxe</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$version</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
<key>NSLocalNetworkUsageDescription</key><string>TinyPXE answers boot requests from computers on your local network.</string>
</dict></plist>
P
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
ditto -c -k --keepParent "$app" "dist/TinyPXE-$version.zip"
lipo -archs "$app/Contents/MacOS/TinyPXE"
