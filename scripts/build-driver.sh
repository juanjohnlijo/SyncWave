#!/bin/bash
# Builds the SyncWave virtual audio device (AudioServerPlugIn) into build/SyncWave.driver.
# Install:  sudo ./scripts/install-driver.sh
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=build/SyncWave.driver
rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS"
clang -O2 -Wall -bundle -arch arm64 -arch x86_64 -mmacosx-version-min=11.0 \
    -framework CoreAudio -framework CoreFoundation \
    -o "$OUT/Contents/MacOS/SyncWave" Driver/SyncWaveDriver.c
cp Driver/Info.plist "$OUT/Contents/Info.plist"
codesign --force --sign - "$OUT"
echo "Built $OUT"
