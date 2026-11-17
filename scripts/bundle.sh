#!/bin/sh
# Builds a release TrueSweep.app next to Package.swift.
set -eu
cd "$(dirname "$0")/.."
swift build -c release --product TrueSweep
APP=TrueSweep.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/TrueSweep "$APP/Contents/MacOS/TrueSweep"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>TrueSweep</string>
  <key>CFBundleIdentifier</key><string>dev.local.truesweep</string>
  <key>CFBundleExecutable</key><string>TrueSweep</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
echo "Built $(pwd)/$APP"
