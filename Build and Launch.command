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
# The "VE-22 Studio" audio device (BlackHole-based, GPL-3.0), installed from the app's Send to DAW panel.
bash scripts/build-driver.sh "$APP/Contents/Resources" >/dev/null 2>&1
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleExecutable</key><string>VE22Studio</string><key>CFBundleIdentifier</key><string>local.ve22studio</string><key>CFBundleName</key><string>VE22 Studio</string><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleVersion</key><string>90</string><key>CFBundleShortVersionString</key><string>0.21.58</string><key>LSMinimumSystemVersion</key><string>12.0</string><key>NSHighResolutionCapable</key><true/><key>NSMicrophoneUsageDescription</key><string>VE-22 Studio uses audio inputs to play your voice through the VE-22 and to measure the pedal.</string></dict></plist>
PLIST
OBJ="$BUILD_DIR/MIDI.o"
xcrun clang -c MIDI.c -o "$OBJ" -target "$ARCH-apple-macos12.0"
xcrun swiftc -O -parse-as-library -import-objc-header MIDI.h Catalog.swift Factory.swift Engine.swift AudioAnalysis.swift Audio.swift Probe.swift Controls.swift DSP.swift PluginScan.swift PluginHost.swift PluginWindows.swift PluginProfiles.swift DAWSend.swift AuxSends.swift Pedalboard.swift NoiseSuppression.swift LiveSafety.swift LiveMode.swift Hardware.swift ChainTest.swift CrashWatch.swift Names.swift Studio.swift Interface.swift PlayUI.swift "$OBJ" -framework CoreMIDI -framework CoreFoundation -framework CoreAudio -framework AudioToolbox -framework AVFoundation -framework CoreAudioKit -target "${ARCH}-apple-macos12.0" -o "$APP/Contents/MacOS/VE22Studio"
if [ "${1:-}" = --build-only ]; then exit 0; fi
mkdir -p "$HOME/Applications"
if [ -d "$DEST" ]; then
  BACKUP="$HOME/Applications/VE22 Studio previous $(date +%Y%m%d-%H%M%S).app"
  mv "$DEST" "$BACKUP"
fi
# Same signature requirement as the releases, so the microphone permission carries over.
codesign --force --sign - --identifier local.ve22studio -r='designated => identifier "local.ve22studio"' "$APP" 2>/dev/null || true
if ! mv "$APP" "$DEST"; then
  if [ -n "${BACKUP:-}" ]; then mv "$BACKUP" "$DEST"; fi
  exit 1
fi
open "$DEST"
