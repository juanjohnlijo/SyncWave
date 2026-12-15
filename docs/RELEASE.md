# Releasing SyncWave

One command builds a clean, distributable release in `dist/`. The development build in `build/` is not touched.

```bash
./scripts/release.sh
```

| Output | What it is |
|---|---|
| `dist/SyncWave.app` | Universal 2 app (arm64 + x86_64), hardened runtime, with the optional sound output driver inside |
| `dist/SyncWave-<version>.dmg` | Drag-to-Applications installer with the SyncWave background |
| `dist/SyncWave-<version>.dmg.sha256` | Checksum to publish next to the download |
| `dist/symbols/` | Debug symbols, used to read crash reports. Keep them, but don't ship them. |

## Release configuration (`scripts/release.config`)

| Setting | Meaning |
|---|---|
| `VERSION` | Version shown to users, e.g. `1.0.0`. |
| `BUILD` | Build number. Increase it for every release you distribute. |
| `BUNDLE_ID` | Defaults to `app.unison.Unison`. Changing it makes macOS treat SyncWave as a new app: existing users lose their settings, and microphone and system-audio permissions are asked again. Keep it unless you have a reason to change it. |
| `SIGN_IDENTITY` | Your Developer ID Application certificate. If empty, the app gets an ad-hoc signature that only works on the Mac that built it. |
| `NOTARY_PROFILE` | Name of a stored notarytool profile. If empty, notarization is skipped. |

Both `SIGN_IDENTITY` and `NOTARY_PROFILE` can also be passed as environment variables. No password or key is ever written to a file.

## What the script does

1. **Clean:** deletes and recreates `dist/`.
2. **Build the app:** `swift build -c release --arch arm64 --arch x86_64`, producing one Universal 2 binary.
3. **Build the driver:** `clang -arch arm64 -arch x86_64` for the sound output driver (deployment target macOS 11; the driver is never loaded on systems older than the app supports).
4. **Assemble the bundle:**
   - Sets the version, build number and bundle ID.
   - Strips the binary and moves its debug symbols to `dist/symbols`.
   - Clears extended attributes.
5. **Sign from the inside out:** the driver first, then the app.
   - Both use hardened runtime and `--timestamp`.
   - The app has one entitlement, `com.apple.security.device.audio-input`, which the hardened runtime requires for microphone calibration. It has no sandbox, so it uses no further entitlements.
   - No exceptions (JIT, unsigned memory, library validation, …) are needed or used.
6. **Verify:**
   - `codesign --verify --strict --deep`.
   - Both binaries are checked to contain x86_64 and arm64.
   - The app may link only `/System/Library` and `/usr/lib`; the build fails otherwise.
   - The binary is scanned for development paths.
7. **Notarize the app** (if a profile is set): zip, `notarytool submit --wait`, then `stapler staple` on the app. The stapled app keeps working offline after it is copied out of the DMG.
8. **Build the DMG** (`scripts/make-dmg.sh`):
   - Contents: the app, an Applications shortcut, the background and a volume icon.
   - Layout: Finder icon view.
   - Format: compressed UDZO.
9. **Sign, notarize and staple the DMG**, then validate it.
10. **Gatekeeper check:** `spctl --assess`, then a SHA-256 checksum of the DMG.

## Code signing and notarization: what you need to provide

None of this can be created for you. Each item belongs to your Apple account.

1. **Apple Developer Program membership.** This is the paid individual or organization account at developer.apple.com.
2. **A "Developer ID Application" certificate in your login keychain.**
   - In Xcode: Settings › Accounts › Manage Certificates › + › Developer ID Application.
   - Or on developer.apple.com: Certificates › + › Developer ID Application, from a CSR made in Keychain Access.
   - Check it is installed:

     ```bash
     security find-identity -v -p codesigning
     ```

   - The line you need looks like `Developer ID Application: Your Name (TEAMID)`.
   - "Apple Development" or "Mac App Distribution" certificates will not work for a DMG.
3. **An app-specific password** for notarization. Create it at appleid.apple.com › Sign-In and Security › App-Specific Passwords.
4. **Store the notarization credentials once.** This puts them in your keychain, not in the project:

   ```bash
   xcrun notarytool store-credentials SyncWaveNotary --apple-id "you@example.com" --team-id TEAMID
   ```

   It asks for the app-specific password.
5. **Release:**

   ```bash
   SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" NOTARY_PROFILE=SyncWaveNotary ./scripts/release.sh
   ```

   On success the log shows `status: Accepted` twice (app and DMG), then `The validate action worked!` and `accepted source=Notarized Developer ID`.

If notarization is rejected, run `xcrun notarytool log <submission-id> --keychain-profile SyncWaveNotary` to see why.

The first DMG build may show "Terminal wants to control Finder". Allow it, because that is how the window layout is set. If it is refused, the DMG still works but opens as a plain window.

## Supported systems

| | |
|---|---|
| **macOS** | **14.2 (Sonoma) or later.** 14.2 is the first version with the Core Audio process tap that System Audio uses. The app's binary is built for 14.0, but `LSMinimumSystemVersion` 14.2 stops it from launching earlier. Liquid Glass styling is used on macOS 26 and later; earlier versions get the frosted-material fallback built into the code. |
| **Architectures** | Universal 2: native arm64 (all Apple silicon, M1 and later) and native x86_64 (Intel). |
| **Intel Macs** | Any Intel Mac that runs macOS 14 Sonoma (Apple's list: MacBook Air 2018+, MacBook Pro 2018+, Mac mini 2018+, iMac 2019+, iMac Pro, Mac Pro 2019). |
| **Memory** | About 30 MB when idle, measured in the release build. There are no RAM-dependent code paths; the largest buffer is the 1 M-frame shared timeline (8 MB for stereo). |
| **Dependencies** | Apple system frameworks only (Core Audio, AudioToolbox, AVFoundation, Accelerate, SwiftUI, AppKit) and the Swift runtime that is part of macOS. There is nothing third-party to bundle, and no Python, Homebrew, Xcode or terminal is needed by users. |

## How SyncWave adapts to the Mac it runs on

These behaviours are already part of the engine and have been verified by tests:

- **Per-device format:** each speaker is driven at its own sample rate and channel count.
  - The clock master and clock siblings are bit-perfect.
  - Other speakers get 192-tap sinc resampling, with drift tracked by a PI controller.
  - "Match speaker sample rate" switches a device to the file's rate when it can, and restores the original rate on quit.
- **Device changes:**
  - Hot-plug, disconnect and reconnect are followed through Core Audio property listeners.
  - A disconnected speaker is shown as such and rejoins automatically.
  - A stalled Bluetooth link is detected after 1.5 s without callbacks.
- **Live buffer:** in System Audio mode, the end-to-end delay grows in 20 ms steps when any speaker starves, up to +400 ms.

Added for this release (UI and launch only; the audio engine is unchanged):

- **Hidden window:**
  - When the window is hidden, minimized or fully covered, the interface refreshes once a second instead of 15 times.
  - The engine's housekeeping (end-of-file detection, live-buffer growth, stall detection) keeps its full rate.
- **Meters on their own:** level meters update through their own store, and the rest of the interface redraws only when a displayed value changes.
  - Measured with the release build idle in File mode and the window visible: 6.0% → 0.9% of one core, 134 MB → 29 MB.
  - Not yet re-measured while playing (see the testing report).
- **Timer tolerance:** the UI timer has a 10 ms tolerance, so macOS can coalesce wake-ups.
- **Automatic graphics switching:** `NSSupportsAutomaticGraphicsSwitching` lets Intel MacBook Pros with two GPUs stay on the low-power GPU.
- **Launch log:** a system profile is written to the log at launch: model, CPU, process architecture, Rosetta, cores, RAM, macOS version, plus every device with its rate and reported latency.
- **Rosetta notice:** if the app runs translated under Rosetta, Attention explains how to switch back to native.

## Permissions

| Permission | When it is asked | If denied |
|---|---|---|
| Microphone | Only when you start a calibration or Verify sync (`AVCaptureDevice.requestAccess`). | Calibration stops with: "Microphone access is denied. Allow SyncWave in System Settings › Privacy & Security › Microphone." Playback and everything else keep working. Macs without a suitable microphone get a "No suitable microphone found" message. |
| System Audio Recording | The first time you press Play in System Audio mode without the SyncWave sound output selected. | macOS gives SyncWave silence instead of an error. After 10 s of pure silence, Attention says to check System Settings › Privacy & Security › Screen & System Audio Recording. If creating the tap fails, the error banner names the same place. |
| Administrator password | Only for SyncWave › Install / Remove SyncWave Sound Output… (optional). | Nothing changes. The password is typed into macOS's own dialog; SyncWave never sees it. |

No other permissions, entitlements or background processes are used. The app quits when its window is closed.

## The optional SyncWave sound output

- **What it is:** a Core Audio plug-in (a virtual sound output) shipped inside the app at `Contents/Resources/SyncWave.driver`. Users never need a terminal for it.
- **Installing:**
  - Choose SyncWave › Install SyncWave Sound Output… and enter the administrator password in macOS's dialog.
  - The app copies the driver to `/Library/Audio/Plug-Ins/HAL` and restarts Core Audio, so all sound pauses for about 2 s.
  - If the bundled driver's build number is newer than the installed one, the Install command's dialog offers "Update" instead.
  - The same menu also has Remove SyncWave Sound Output….
- **Optional:** System Audio works without it on macOS 14.2+. The driver's benefit is that the user can pick "SyncWave" as the Mac's output, with no capture permission and no muting of the original output.
