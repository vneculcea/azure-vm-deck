#!/bin/bash
# Builds dist/VM Deck.app. Run scripts/build-engine.sh first.
set -euo pipefail
cd "$(dirname "$0")"
VERSION=$(sed -n 's/.*static let version = "\(.*\)"/\1/p' Sources/AppModel.swift)
T=arm64-apple-macos15.0; O=.build${TESTING:+/test}; APP="${OUT:-dist}/VM Deck.app"; OPT="${OPT:--O} ${TESTING:+-D TESTING}"
mkdir -p $O "${OUT:-dist}"
SDK=$(xcrun --show-sdk-path)
clang -c -O2 -fobjc-arc -Wall -Wno-deprecated-declarations -target $T -isysroot "$SDK" -Ivendor/include Sources/RDPView.m -o $O/RDPView.o &
OBJC=$!
swiftc $OPT -swift-version 5 -parse-as-library -target $T -sdk "$SDK" -module-name AzureVMDeck -import-objc-header Sources/RDPView.h -wmo -emit-object -o $O/app.o Sources/*.swift
wait $OBJC
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Licenses"
swiftc -target $T -sdk "$SDK" $O/app.o $O/RDPView.o vendor/lib/libfreerdp-client3.a vendor/lib/libfreerdp3.a vendor/lib/libremdesk-common.a vendor/lib/librdpsnd-common.a vendor/lib/libwinpr3.a vendor/lib/libssl.a vendor/lib/libcrypto.a vendor/lib/libjansson.a -lz \
  $(for f in Cocoa QuartzCore WebKit Security SystemConfiguration AudioToolbox AudioUnit CoreAudio CoreMedia CoreVideo VideoToolbox AVFoundation IOKit Carbon Foundation Network; do echo -framework $f; done) \
  -Xlinker -w -o "$APP/Contents/MacOS/AzureVMDeck"
strip -x "$APP/Contents/MacOS/AzureVMDeck" 2>/dev/null
if [ -d vendor/engine ]; then ditto vendor/engine "$APP/Contents/Resources/engine"; else echo "No vendor/engine: this build cannot run local VMs"; fi
cp Resources/AzureVmDeck.icns "$APP/Contents/Resources/"; cp -R vendor/licenses/ "$APP/Contents/Resources/Licenses/"
cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.vneculcea.azure-vm-deck</string>
<key>CFBundleName</key><string>VM Deck</string>
<key>CFBundleExecutable</key><string>AzureVMDeck</string>
<key>CFBundleIconFile</key><string>AzureVmDeck</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$VERSION</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSLocalNetworkUsageDescription</key><string>VM Deck connects to computers and VMs on your network.</string>
</dict></plist>
P
codesign --force --sign "${SIGN_ID:--}" "$APP"
echo "Built $APP ($VERSION)"
