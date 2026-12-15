#!/bin/bash
# Clean production build of SyncWave: Universal 2 app + bundled sound output driver,
# signed (Developer ID + hardened runtime when configured), notarized and stapled when a
# notary profile is set, packaged as dist/SyncWave-<version>.dmg.
#   ./scripts/release.sh
# Output goes to ./dist only; the development build in ./build is untouched.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/release.config

DIST=dist
APP="$DIST/SyncWave.app"
DMG="$DIST/SyncWave-$VERSION.dmg"
ENT=Resources/Unison.entitlements
step() { printf '\n== %s\n' "$*"; }
fail() { echo "ERROR: $*" >&2; exit 1; }

step "Clean"
rm -rf "$DIST"; mkdir -p "$DIST/symbols"

step "Build Universal 2 app (arm64 + x86_64, release)"
swift build -c release --arch arm64 --arch x86_64 --product Unison
BIN="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"

step "Build sound output driver (arm64 + x86_64)"
DRV_TMP="$DIST/.driver"; mkdir -p "$DRV_TMP/SyncWave.driver/Contents/MacOS"
clang -O2 -Wall -bundle -arch arm64 -arch x86_64 -mmacosx-version-min=11.0 \
    -framework CoreAudio -framework CoreFoundation \
    -o "$DRV_TMP/SyncWave.driver/Contents/MacOS/SyncWave" Driver/SyncWaveDriver.c
cp Driver/Info.plist "$DRV_TMP/SyncWave.driver/Contents/Info.plist"

step "Assemble $APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Unison" "$APP/Contents/MacOS/SyncWave"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
cp -R "$DRV_TMP/SyncWave.driver" "$APP/Contents/Resources/"
rm -rf "$DRV_TMP"
PB=/usr/libexec/PlistBuddy
$PB -c "Set :CFBundleShortVersionString $VERSION" -c "Set :CFBundleVersion $BUILD" -c "Set :CFBundleIdentifier $BUNDLE_ID" "$APP/Contents/Info.plist"
$PB -c "Set :CFBundleShortVersionString $VERSION" -c "Set :CFBundleVersion $BUILD" "$APP/Contents/Resources/SyncWave.driver/Contents/Info.plist"
# Debug symbols stay outside the app (for crash reports), the shipped binary is stripped.
[ -d "$BIN/Unison.dSYM" ] && cp -R "$BIN/Unison.dSYM" "$DIST/symbols/SyncWave.app.dSYM"
strip -x "$APP/Contents/MacOS/SyncWave"
xattr -cr "$APP"

step "Sign"
if [ -n "$SIGN_IDENTITY" ]; then
    SIGN=(--force --options runtime --timestamp --sign "$SIGN_IDENTITY")
    echo "Developer ID: $SIGN_IDENTITY"
else
    SIGN=(--force --options runtime --sign -)
    echo "No SIGN_IDENTITY: ad-hoc signature (for testing on this Mac only)."
fi
# Inside out: nested code first, then the app.
codesign "${SIGN[@]}" "$APP/Contents/Resources/SyncWave.driver"
codesign "${SIGN[@]}" --entitlements "$ENT" "$APP"

step "Verify app"
codesign --verify --strict --deep --verbose=2 "$APP"
for f in "$APP/Contents/MacOS/SyncWave" "$APP/Contents/Resources/SyncWave.driver/Contents/MacOS/SyncWave"; do
    archs=$(lipo -archs "$f"); echo "$(basename "$(dirname "$(dirname "$(dirname "$f")")")")/$(basename "$f"): $archs"
    [[ "$archs" == *x86_64* && "$archs" == *arm64* ]] || fail "$f is not universal ($archs)"
done
# Only Apple system libraries may be linked: nothing outside /System or /usr/lib.
if otool -L "$APP/Contents/MacOS/SyncWave" | tail -n +2 | grep -v -E '^\s+(/System/Library/|/usr/lib/)' | grep -v ':$'; then
    fail "links a non-system library"
fi
if strings "$APP/Contents/MacOS/SyncWave" | grep -E '/Users/|/scratch|\.build/' | grep -v -E '^/Users/Shared' | head -3 | grep -q .; then
    echo "WARNING: binary mentions development paths (usually harmless #file strings):"
    strings "$APP/Contents/MacOS/SyncWave" | grep -E '/Users/|\.build/' | head -3
fi
codesign -d --entitlements :- "$APP" 2>/dev/null | grep -A1 "<key>" | grep key | sed 's/^/  entitlement: /'
codesign -dv "$APP" 2>&1 | grep -E "Runtime|flags=" | sed 's/^/  /'

notarize() { # $1 = file to submit
    xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait | tee "$DIST/notary-$(basename "$1").log"
    grep -q "status: Accepted" "$DIST/notary-$(basename "$1").log" || fail "notarization rejected; see: xcrun notarytool log <id> --keychain-profile $NOTARY_PROFILE"
}

if [ -n "$NOTARY_PROFILE" ]; then
    [ -n "$SIGN_IDENTITY" ] || fail "notarization needs SIGN_IDENTITY"
    step "Notarize app"
    ditto -c -k --keepParent "$APP" "$DIST/SyncWave-notarize.zip"
    notarize "$DIST/SyncWave-notarize.zip"
    rm "$DIST/SyncWave-notarize.zip"
    xcrun stapler staple "$APP"
fi

step "Build DMG"
./scripts/make-dmg.sh "$APP" "$DMG" "$VERSION"
if [ -n "$SIGN_IDENTITY" ]; then codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG"; fi

if [ -n "$NOTARY_PROFILE" ]; then
    step "Notarize DMG"
    notarize "$DMG"
    xcrun stapler staple "$DMG"
    xcrun stapler validate "$DMG"
fi

step "Gatekeeper assessment"
if spctl --assess --type execute -vv "$APP" 2>&1; then echo "Gatekeeper: app accepted"; else
    echo "Gatekeeper: app NOT accepted (expected until it is Developer ID signed and notarized)"; fi
if [ -n "$SIGN_IDENTITY" ]; then spctl --assess --type open --context context:primary-signature -vv "$DMG" 2>&1 || true; fi

shasum -a 256 "$DMG" | tee "$DMG.sha256"
echo; echo "Done: $DMG"
