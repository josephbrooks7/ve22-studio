#!/bin/bash
# Builds the "VE-22 Studio" audio device: BlackHole 0.7.1 (GPL-3.0, Existential Audio, Driver/LICENSE-BlackHole)
# with our name, so a DAW lists the app's audio as "VE-22 Studio". Two channels, its own bundle id and factory id
# (it can sit beside a real BlackHole). Usage: scripts/build-driver.sh OUT_DIR  → OUT_DIR/VE22StudioAudio.driver
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="${1:?output folder}"
B="$OUT/VE22StudioAudio.driver"
rm -rf "$B"; mkdir -p "$B/Contents/MacOS" "$B/Contents/Resources"
clang -bundle -O2 -arch x86_64 -arch arm64 -mmacosx-version-min=10.13 \
  -DkDriver_Name='"VE-22 Studio"' -DkHas_Driver_Name_Format=false \
  -DkDevice_Name='"VE-22 Studio"' -DkDevice2_Name='"VE-22 Studio Mirror"' \
  -DkManufacturer_Name='"VE-22 Studio"' -DkPlugIn_BundleID='"com.ve22studio.audiodevice"' \
  -DkPlugIn_Icon='"VE22StudioAudio.icns"' -DkNumber_Of_Channels=2 -DkCanBeDefaultSystemDevice=false \
  -framework CoreAudio -framework CoreFoundation -framework Accelerate \
  Driver/BlackHole.c -o "$B/Contents/MacOS/VE22StudioAudio"
cp Driver/LICENSE-BlackHole "$B/Contents/Resources/LICENSE-BlackHole.txt"
cat > "$B/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key><string>English</string>
	<key>CFBundleExecutable</key><string>VE22StudioAudio</string>
	<key>CFBundleIdentifier</key><string>com.ve22studio.audiodevice</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>CFBundleName</key><string>VE-22 Studio Audio</string>
	<key>CFBundlePackageType</key><string>BNDL</string>
	<key>CFBundleShortVersionString</key><string>1.0 (BlackHole 0.7.1)</string>
	<key>CFBundleSignature</key><string>????</string>
	<key>CFBundleVersion</key><string>1</string>
	<key>NSHumanReadableCopyright</key><string>Based on BlackHole by Existential Audio Inc., GPL-3.0. Source: Driver/ in the VE-22 Studio repository.</string>
	<key>CFPlugInFactories</key>
	<dict><key>7C1F2E4A-5B3D-4E8F-9A61-22D5E0B7C4A9</key><string>BlackHole_Create</string></dict>
	<key>CFPlugInTypes</key>
	<dict><key>443ABAB8-E7B3-491A-B985-BEB9187030DB</key><array><string>7C1F2E4A-5B3D-4E8F-9A61-22D5E0B7C4A9</string></array></dict>
</dict>
</plist>
PLIST
codesign --force --sign - "$B" >/dev/null 2>&1 || true
echo "$B"
