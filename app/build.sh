#!/bin/bash
# Builds build/Transcribe.app (menu bar app, no Dock icon).
set -euo pipefail
cd "$(dirname "$0")"
APP=build/Transcribe.app
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -swift-version 5 -target arm64-apple-macos26.0 Sources/*.swift -o "$APP/Contents/MacOS/Transcribe"
cp Info.plist "$APP/Contents/Info.plist"
cp process.py "$APP/Contents/Resources/process.py"
codesign --force --deep -s - "$APP"
echo "Built $APP"
