#!/bin/bash
# Packages an app into a drag-to-install DMG with the SyncWave background.
#   ./scripts/make-dmg.sh dist/SyncWave.app dist/SyncWave-1.0.0.dmg 1.0.0
# Window layout is set through Finder (macOS may ask once to let your terminal control
# Finder). If that is refused the DMG still works, just without the arranged window.
set -euo pipefail
cd "$(dirname "$0")/.."
APP="$1"; OUT="$2"; VERSION="${3:-}"
VOL="SyncWave"
STAGE="$(mktemp -d)"; RW="$(mktemp -u).dmg"
trap 'rm -rf "$STAGE" "$RW"' EXIT

[ -d "/Volumes/$VOL" ] && { echo "Eject the mounted “$VOL” volume first." >&2; exit 1; }

cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
mkdir "$STAGE/.background"
cp Resources/DMG/background.tiff "$STAGE/.background/background.tiff"
cp Resources/AppIcon.icns "$STAGE/.VolumeIcon.icns"

SIZE_MB=$(( $(du -sm "$STAGE" | cut -f1) + 20 ))
hdiutil create -quiet -srcfolder "$STAGE" -volname "$VOL" -fs HFS+ -format UDRW -size "${SIZE_MB}m" "$RW"
MNT="$(hdiutil attach -readwrite -noverify -noautoopen "$RW" | awk -F'\t' '/Apple_HFS/ {print $NF}')"
[ -n "$MNT" ] || { echo "could not mount $RW" >&2; exit 1; }

# Custom volume icon
if command -v SetFile >/dev/null; then SetFile -a C "$MNT"; fi

if osascript <<APPLESCRIPT
tell application "Finder"
    tell disk "$VOL"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {200, 120, 840, 548}
        set opts to the icon view options of container window
        set arrangement of opts to not arranged
        set icon size of opts to 112
        set text size of opts to 13
        set background picture of opts to file ".background:background.tiff"
        set position of item "SyncWave.app" of container window to {160, 200}
        set position of item "Applications" of container window to {480, 200}
        update without registering applications
        delay 1
        close
    end tell
end tell
APPLESCRIPT
then echo "Finder layout applied"; else echo "WARNING: Finder layout not applied (Finder automation refused?). DMG will open as a plain window."; fi

chmod -Rf go-w "$MNT" || true
sync
hdiutil detach -quiet "$MNT" || { sleep 2; hdiutil detach -force -quiet "$MNT"; }
rm -f "$OUT"
hdiutil convert -quiet "$RW" -format UDZO -imagekey zlib-level=9 -o "$OUT"
echo "Wrote $OUT ($(du -h "$OUT" | cut -f1))"
