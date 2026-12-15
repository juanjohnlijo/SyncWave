#!/bin/bash
# Installs (or with --uninstall removes) the SyncWave audio device. Needs sudo.
# Restarting coreaudiod interrupts all audio on the Mac for a second or two.
set -euo pipefail
cd "$(dirname "$0")/.."
DEST=/Library/Audio/Plug-Ins/HAL/SyncWave.driver
if [ "${1:-}" = "--uninstall" ]; then
    rm -rf "$DEST"; echo "Removed $DEST"
else
    [ -d build/SyncWave.driver ] || { echo "Run scripts/build-driver.sh first"; exit 1; }
    rm -rf "$DEST"; cp -R build/SyncWave.driver "$DEST"; chown -R root:wheel "$DEST"; echo "Installed $DEST"
fi
killall -9 coreaudiod 2>/dev/null || true
echo "Core Audio restarted."
