#!/bin/sh
# Builds build/Whamageddon.app. Usage: ./build.sh [path/to/model.eim]
set -e
cd "$(dirname "$0")"
EIM="${1:-model.eim}"
APP=build/Whamageddon.app
[ -f "$EIM" ] || { echo "model not found: $EIM (pass the Edge Impulse macOS .eim as the first argument)"; exit 1; }
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -swift-version 5 Whamageddon.swift -o "$APP/Contents/MacOS/Whamageddon"
cp Info.plist "$APP/Contents/"
cp "$EIM" "$APP/Contents/Resources/model.eim"
chmod +x "$APP/Contents/Resources/model.eim"
codesign --force --sign - "$APP/Contents/Resources/model.eim"
codesign --force --sign - "$APP"
echo "built $APP"
