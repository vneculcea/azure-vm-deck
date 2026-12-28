#!/bin/bash
# Makes "dist/VM Deck <version>.pkg" from dist/VM Deck.app. It can install for one user, without an admin password.
set -euo pipefail
cd "$(dirname "$0")/.."; APP="dist/VM Deck.app"
V=$(defaults read "$PWD/$APP/Contents/Info" CFBundleShortVersionString); T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir "$T/root"; ditto "$APP" "$T/root/VM Deck.app"
pkgbuild --quiet --analyze --root "$T/root" "$T/c.plist"
/usr/libexec/PlistBuddy -c 'Set :0:BundleIsRelocatable false' "$T/c.plist" 2>/dev/null || /usr/libexec/PlistBuddy -c 'Add :0:BundleIsRelocatable bool false' "$T/c.plist"
pkgbuild --quiet --root "$T/root" --component-plist "$T/c.plist" --install-location /Applications --identifier com.vneculcea.azure-vm-deck --version "$V" "$T/app.pkg"
cat > "$T/dist.xml" <<X
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
  <title>VM Deck $V</title>
  <options customize="never" require-scripts="false" hostArchitectures="arm64"/>
  <domains enable_anywhere="false" enable_currentUserHome="true" enable_localSystem="true"/>
  <volume-check><allowed-os-versions><os-version min="15.0"/></allowed-os-versions></volume-check>
  <choices-outline><line choice="app"/></choices-outline>
  <choice id="app" title="VM Deck"><pkg-ref id="com.vneculcea.azure-vm-deck"/></choice>
  <pkg-ref id="com.vneculcea.azure-vm-deck" version="$V">app.pkg</pkg-ref>
</installer-gui-script>
X
OUT="dist/VM Deck $V.pkg"; rm -f "$OUT"
productbuild --quiet --distribution "$T/dist.xml" --package-path "$T" ${INSTALLER_SIGN_ID:+--sign "$INSTALLER_SIGN_ID"} "$OUT"
ls -lh "$OUT"
