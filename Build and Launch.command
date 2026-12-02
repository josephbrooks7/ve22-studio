#!/bin/bash
set -eu
cd "$(dirname "$0")"
DEST="$HOME/Applications/VE22 Studio.app"
BUILD_DIR=$(mktemp -d /tmp/ve22app.XXXXXX)
trap 'rm -rf "$BUILD_DIR"' EXIT
APP="$BUILD_DIR/VE22 Studio.app"
ARCH=$(uname -m)
if [ "${1:-}" = --build-only ]; then
  APP="$2"
  ARCH="$3"
fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Pedal.jpg "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleExecutable</key><string>VE22Studio</string><key>CFBundleIdentifier</key><string>local.ve22studio</string><key>CFBundleName</key><string>VE22 Studio</string><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleVersion</key><string>10</string><key>CFBundleShortVersionString</key><string>0.4.0</string><key>LSMinimumSystemVersion</key><string>12.0</string><key>NSHighResolutionCapable</key><true/></dict></plist>
PLIST
OBJ="$BUILD_DIR/MIDI.o"
xcrun clang -c MIDI.c -o "$OBJ" -target "$ARCH-apple-macos12.0"
xcrun swiftc -parse-as-library -import-objc-header MIDI.h Catalog.swift Factory.swift Engine.swift Studio.swift "$OBJ" -framework CoreMIDI -framework CoreFoundation -target "${ARCH}-apple-macos12.0" -o "$APP/Contents/MacOS/VE22Studio"
if [ "${1:-}" = --build-only ]; then exit 0; fi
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
