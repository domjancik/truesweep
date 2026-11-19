#!/bin/sh
# Builds a release TrueSweep.app next to Package.swift.
set -eu
cd "$(dirname "$0")/.."
# ARCH_FLAGS="--arch arm64 --arch x86_64" builds a universal binary (see release.sh).
swift build -c release --product TrueSweep ${ARCH_FLAGS:-}
# Xcode and CommandLineTools put universal builds in different folders.
BIN=$(swift build -c release ${ARCH_FLAGS:-} --show-bin-path)
# VERSION is set by release.sh; such builds also update themselves from GitHub releases.
VERSION=${VERSION:-0.0.0}
if [ "$VERSION" = "0.0.0" ]; then AUTO_UPDATE=false; else AUTO_UPDATE=true; fi
APP=TrueSweep.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/TrueSweep" "$APP/Contents/MacOS/TrueSweep"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>TrueSweep</string>
  <key>CFBundleIdentifier</key><string>dev.local.truesweep</string>
  <key>CFBundleExecutable</key><string>TrueSweep</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>TrueSweepAutoUpdate</key><$AUTO_UPDATE/>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
# A stable identity keeps macOS privacy grants across rebuilds; see make-signing-cert.sh.
KC="$HOME/Library/Keychains/truesweep-signing.keychain-db"
if [ -f "$KC" ]; then
    security unlock-keychain -p "" "$KC"
    codesign --force --keychain "$KC" --sign "TrueSweep Local Signing" "$APP"
else
    echo "warning: ad-hoc signing; run scripts/make-signing-cert.sh so permissions survive rebuilds" >&2
    codesign --force --sign - "$APP"
fi
echo "Built $(pwd)/$APP"
