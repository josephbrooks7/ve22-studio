#!/bin/bash
# One installer: VE22 Studio.app into /Applications and the "VE-22 Studio" audio device into
# /Library/Audio/Plug-Ins/HAL, then the audio service restarts. Usage: scripts/make-pkg.sh APP VERSION OUT.pkg
set -euo pipefail
cd "$(dirname "$0")/.."
APP="$1"; VERSION="$2"; OUT="$3"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/root/Applications" "$WORK/root/Library/Audio/Plug-Ins/HAL" "$WORK/scripts"
ditto "$APP" "$WORK/root/Applications/VE22 Studio.app"
ditto "$APP/Contents/Resources/VE22StudioAudio.driver" "$WORK/root/Library/Audio/Plug-Ins/HAL/VE22StudioAudio.driver"
cp Installer/postinstall "$WORK/scripts/postinstall"
pkgbuild --analyze --root "$WORK/root" "$WORK/components.plist" >/dev/null
# Always into /Applications (not wherever an older copy happens to be).
# and never skipped because a copy of the same version is already there.
for i in 0 1; do
  /usr/libexec/PlistBuddy -c "Set :$i:BundleIsRelocatable false" "$WORK/components.plist" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Set :$i:BundleIsVersionChecked false" "$WORK/components.plist" 2>/dev/null || true
done
pkgbuild --root "$WORK/root" --component-plist "$WORK/components.plist" --scripts "$WORK/scripts" \
  --identifier local.ve22studio.pkg --version "$VERSION" --install-location / "$OUT"
