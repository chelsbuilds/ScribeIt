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
# Sign with the stable local identity (run ./setup-signing.sh once). A stable identity is what lets
# macOS keep the Screen & System Audio Recording permission across rebuilds.
KC="$HOME/.scribeit-signing/signing.keychain-db"
if [ -f "$KC" ]; then
  security unlock-keychain -p "" "$KC"
  # codesign only sees the identity while the keychain is on the search list: add it briefly, then restore.
  OLD=$(security list-keychains -d user | tr -d '"' | xargs)
  trap 'security list-keychains -d user -s $OLD' EXIT
  security list-keychains -d user -s "$KC" $OLD
  codesign --force --deep -s "ScribeIt Local Signing" "$APP"
  security list-keychains -d user -s $OLD
else
  echo "warning: no signing identity (run ./setup-signing.sh); falling back to ad-hoc, permissions will reset every build" >&2
  codesign --force --deep -s - "$APP"
fi
pkill -x ScribeIt 2>/dev/null || true
rm -rf "$HOME/Applications/ScribeIt.app" build
mkdir -p "$HOME/Applications"
cp -R "$APP" "$HOME/Applications/ScribeIt.app"
rm -rf "$TMP"
echo "Installed ~/Applications/ScribeIt.app"
