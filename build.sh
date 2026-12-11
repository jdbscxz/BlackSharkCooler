#!/bin/zsh
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
APP="$DIR/BlackSharkCooler.app"

pkill -x BlackSharkCooler 2>/dev/null || true

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$DIR/Info.plist" "$APP/Contents/Info.plist"

swiftc -O \
    -framework Cocoa \
    -framework SwiftUI \
    -framework Charts \
    -framework CoreBluetooth \
    "$DIR/main.swift" \
    -o "$APP/Contents/MacOS/BlackSharkCooler"

codesign --force --deep --sign - "$APP"

echo "Built: $APP"
