#!/bin/bash
# Builds ScribeIt and installs it to ~/Applications (the only copy; no spare app is left in the project).
set -euo pipefail
cd "$(dirname "$0")"
TMP=$(mktemp -d)
APP="$TMP/ScribeIt.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -swift-version 5 -target arm64-apple-macos26.0 Sources/*.swift -o "$APP/Contents/MacOS/ScribeIt"
cp Info.plist "$APP/Contents/Info.plist"
cp process.py "$APP/Contents/Resources/process.py"
# A fixed designated requirement keeps macOS privacy permissions valid across rebuilds
# (the default ad-hoc requirement is a hash of the binary, which changes every build).
codesign --force --deep -s - -r='designated => identifier "local.scribeit.menubar"' "$APP"
pkill -x ScribeIt 2>/dev/null || true
rm -rf "$HOME/Applications/ScribeIt.app" build
mkdir -p "$HOME/Applications"
cp -R "$APP" "$HOME/Applications/ScribeIt.app"
rm -rf "$TMP"
echo "Installed ~/Applications/ScribeIt.app"
