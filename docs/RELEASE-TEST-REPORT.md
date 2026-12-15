# SyncWave 1.0.0: release testing report (15 Dec 2026)

**Test machine:** one Mac, a 13-inch MacBook Pro with M1 (MacBookPro17,1) and 8 GB of RAM, running macOS 27.2.1.
- **Speakers:** two Bluetooth speakers (ZEB-ASTRA 35 and Zebronics).
- **Other outputs:** MacBook built-in speakers. External Headphones (wired) were not connected during these runs.
- **No access to:** an Intel Mac, other macOS versions, a low-memory Mac, or a second wired output.

How each result was obtained:
- **Hardware:** run on this Mac with its real speakers.
- **Automated:** the `swift test` suite. It uses simulated devices with their own clocks and drives the real render code.
- **Rosetta:** the x86_64 code run on this Mac through Apple's Rosetta translation. It is real Intel machine code, but not real Intel hardware.
- **Not tested:** no result. No compatibility is claimed.

## Build and package checks

| Check | Result | How |
|---|---|---|
| App binary contains arm64 + x86_64 | Pass | `lipo` in release.sh |
| Driver contains arm64 + x86_64 | Pass | `lipo` |
| Minimum OS stamp | Both slices `minos 14.0`; `LSMinimumSystemVersion` 14.2 | `otool -l` |
| Only Apple system libraries linked | Pass (nothing outside `/System/Library` or `/usr/lib`) | `otool -L` in release.sh |
| No development paths needed at runtime | Pass: no resource bundles, no hardcoded paths. The binary has no `/Users/` or `.build/` strings. | grep of sources, `strings` |
| Code signature valid (strict, deep) | Pass, ad-hoc. A Developer ID signature has **not** been made: there is no certificate on this Mac. | `codesign --verify` |
| Hardened runtime on app and driver | Pass (`flags=runtime`) | `codesign -dv` |
| Entitlements | Only `com.apple.security.device.audio-input` | `codesign -d --entitlements` |
| Notarization and stapling | **Not done**: needs your Apple Developer account (see RELEASE.md) | — |
| Gatekeeper | Rejected, which is expected for an ad-hoc signature. It must be re-checked after notarization. | `spctl --assess` |
| DMG integrity | Checksum VALID | `hdiutil verify` |
| DMG layout | The background, app icon, Applications shortcut and arrow display correctly. The labels are readable. | Opened in Finder and checked by screenshot |
| Bundle contents | Only the binary, Info.plist, icon and signed driver (3.2 MB). The DMG is also 3.2 MB. | `find` |
| Settings persist across builds | Pass: same bundle ID, and the existing `devices` / `global` settings were loaded by the release build. Saved tone presets and per-speaker tone are covered by automated decode tests. | Hardware + automated |

## Engine and audio quality

| Check | arm64 (native) | x86_64 (Rosetta) |
|---|---|---|
| Full test suite (34 tests) | 34 / 34 pass | 33 / 34 pass. The failure is the resampler CPU budget test: 4.3% of a core vs the 2% limit. That is emulation overhead in a debug test build, not a functional failure. |
| Clock master bit-perfect | 0 mismatches | 0 mismatches over 237,968 frames |
| Clock sibling bit-perfect and aligned | Pass | Pass, offset −4.1 µs |
| Resampler THD+N (worst) | −137.3 dB | −136.5 dB |
| Followers vs clock master | worst 0.0298 ms | worst 0.0298 ms |
| Drift, relock, false-sibling fallback | Pass | Pass |
| Tone bypass bit-exact; bands, presets, headroom | Pass | Pass, tone THD+N −137.0 dB |
| Tone CPU | 0.04% of a core | 0.055% of a core |

The audio engine (`sync_core.c`, the timing, buffering and drift code) was not changed for this release.

## Running the release app on this Mac (hardware)

| Check | Result |
|---|---|
| Launches from the release bundle, native arm64 | Pass |
| Launches as x86_64 under Rosetta (`open --arch x86_64`) | Pass. The process is confirmed as "X86-64 (translated)". The UI is identical, and the Rosetta notice shows under Attention. |
| Device discovery | All 3 outputs found, both Bluetooth speakers active. The disconnected wired headphones are shown as "will rejoin automatically" (native and Rosetta). |
| Idle CPU, window visible (File mode, 2 BT speakers active) | **Before** the UI optimisation: 6.0% of a core, 134 MB. **After**: 0.9% native, 29 MB. Under Rosetta: 3.5%, 26 MB. |
| CPU while relaying System Audio | Before the optimisation: 27–60% of a core, depending on whether the window was visible. The main UI thread was the cost, not the audio threads (about 3 s of CPU each over the run). **After the optimisation: not yet measured.** It needs a playback session; I did not start audio on your speakers. |
| Menu: About, Install / Remove SyncWave Sound Output | Present. Install and Remove were **not run**: they need your administrator password. |
| Playback, sync, presets, per-speaker tone on these BT speakers | Tested earlier today on this hardware with the development build (see SYNC-ENGINE.md and TONE-AND-UI.md). Not repeated with the release bundle. |

## Not tested (no claim made)

- **A real Intel Mac.** Native Intel performance and Intel Bluetooth/audio hardware have not been tried. Rosetta only shows that the Intel code is correct.
- **Other macOS versions:**
  - macOS 14.2–26 has not been run at all.
  - The pre-Liquid-Glass styling (frosted material, used before macOS 26) has never been seen on screen.
  - The 14.2 process tap path has only been exercised on 27.2.
- **Low-memory Macs:** not tried. At 29 MB idle, memory is not expected to be a constraint, but this is not verified.
- **Speaker combinations:** two or more wired outputs, and a mixed Bluetooth + wired setup, were not available in this session.
- **Long sessions with the release build:** multi-hour playback has not been run. The longest observed in this project is the roughly 4-minute verification in SYNC-ENGINE.md.
- **Disconnect and reconnect with the release build:** a speaker was not deliberately unplugged during this session. The UI's handling of an already-disconnected device was observed.
- **Driver install from the app, notarization, a Gatekeeper launch on a second Mac, and installing from the DMG into /Applications:** all left for you to run.

## Known hardware limitations

- **Bluetooth:**
  - Timing is the least predictable. Speakers' internal buffers can jump by about 10 ms after the stream restarts, so verify sync after reconnecting.
  - Several Bluetooth speakers share one radio, so dropouts are more likely.
  - Bluetooth always re-encodes audio lossily (AAC/SBC, chosen by macOS).
  - A Bluetooth headset whose microphone is in use drops to hands-free mode (low quality). SyncWave warns about it.
- **Built-in speakers:** macOS applies Apple's speaker tuning after SyncWave, and no app can bypass it.
- **Calibration** needs a built-in or USB microphone. Mac mini, Mac Studio and Mac Pro have no built-in microphone.
- **System Audio** needs macOS 14.2+ and the System Audio Recording permission. If the permission is denied, macOS gives silence rather than an error, and SyncWave shows a hint after 10 s.
- **AirPlay outputs** report their latency poorly. Calibrate them like Bluetooth.
