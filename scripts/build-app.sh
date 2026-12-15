#!/bin/bash
# Builds SyncWave.app (release) into ./build and ad-hoc signs it.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product Unison
swift build -c release --product unison-cli
APP=build/SyncWave.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Unison "$APP/Contents/MacOS/SyncWave"
cp .build/release/unison-cli build/syncwave-cli
rm -rf build/Unison.app build/unison-cli
cp Resources/Info.plist "$APP/Contents/Info.plist"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"
codesign --force --sign - --options runtime --entitlements Resources/Unison.entitlements "$APP"
echo "Built $APP"
./scripts/build-driver.sh
