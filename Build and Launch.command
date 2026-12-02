#!/bin/bash
set -e
cd "$(dirname "$0")"
APP="$HOME/Applications/VE22 Studio.app"
DEST="$APP"
APP=$(mktemp -d /tmp/ve22app.XXXXXX)/"VE22 Studio.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Pedal.jpg "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleExecutable</key><string>VE22Studio</string><key>CFBundleIdentifier</key><string>local.ve22studio</string><key>CFBundleName</key><string>VE22 Studio</string><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleVersion</key><string>4</string><key>CFBundleShortVersionString</key><string>0.3.1</string><key>LSMinimumSystemVersion</key><string>12.0</string><key>NSHighResolutionCapable</key><true/></dict></plist>
PLIST
OBJ=$(mktemp /tmp/ve22studio.XXXXXX)
trap 'rm -f "$OBJ"' EXIT
xcrun clang -c MIDI.c -o "$OBJ" -mmacosx-version-min=12.0
xcrun swiftc -parse-as-library -import-objc-header MIDI.h Studio.swift "$OBJ" -framework CoreMIDI -framework CoreFoundation -target "$(uname -m)-apple-macosx12.0" -o "$APP/Contents/MacOS/VE22Studio"
mkdir -p "$HOME/Applications"
if [ -d "$DEST" ]; then
  BACKUP="$HOME/Applications/VE22 Studio previous $(date +%Y%m%d-%H%M%S).app"
  mv "$DEST" "$BACKUP"
fi
if ! mv "$APP" "$DEST"; then
  if [ -n "${BACKUP:-}" ]; then mv "$BACKUP" "$DEST"; fi
  exit 1
fi
open "$DEST"
