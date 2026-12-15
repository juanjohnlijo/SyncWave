# SyncWave

<img src="Resources/Logo.png" width="140" alt="SyncWave logo">

**Play audio across multiple speakers. In sync.**

SyncWave lets you play the same audio through two or more output devices at the same time, including wired, USB, HDMI, Bluetooth and AirPlay speakers.

It automatically adjusts for device latency and clock differences to keep playback synchronized. It also includes microphone-based latency calibration.

**Compatibility:** macOS 14.2+ · Apple Silicon and Intel

## Features

- Synchronized playback across multiple speakers.
- Per-device latency compensation.
- Automatic clock-drift correction.
- Microphone-based latency calibration.
- Support for wired, USB, HDMI, Bluetooth and AirPlay devices.
- Optional virtual audio output for system-wide playback.

## Getting Started

### Build and run

```bash
./scripts/build-app.sh
open build/SyncWave.app
```

This builds the macOS app and command-line tool.

### Run tests

```bash
swift test
```

### Command-line tools

```bash
build/syncwave-cli list
build/syncwave-cli play song.flac --seconds 20 --path
build/syncwave-cli calibrate
build/syncwave-cli test
```

## SyncWave Audio Output (Optional)

SyncWave includes an optional virtual audio device.

Once installed, select **SyncWave** in System Settings → Sound → Output.

Your Mac's audio will then be routed through SyncWave and played across your selected speakers.

To install:

```bash
./scripts/build-app.sh
sudo ./scripts/install-driver.sh
```

To uninstall:

```bash
sudo ./scripts/install-driver.sh --uninstall
```

**Note:** The SyncWave app must be running while the virtual output is selected.

## Why SyncWave?

macOS Multi-Output Devices can play audio through multiple speakers, but they don't provide individual latency compensation for each device.

This can cause noticeable delays between wired and Bluetooth speakers.

SyncWave addresses this with per-device timing adjustments and continuous synchronization.

## Building from Source

```bash
./scripts/build-app.sh
```

The build produces:

- `build/SyncWave.app` — macOS application
- `build/syncwave-cli` — command-line tool
- `build/SyncWave.driver` — virtual audio driver

## Releasing

Build a distributable DMG with:

```bash
./scripts/release.sh
```

For more information:

- [Release Guide](docs/RELEASE.md)
- [Installation Guide](docs/INSTALL.md)
- [Release Test Report](docs/RELEASE-TEST-REPORT.md)
- [Synchronization Engine](docs/SYNC-ENGINE.md)

## Technical Details

SyncWave uses a custom synchronization engine and does not rely on macOS Multi-Output Devices for playback.

For details about its architecture, calibration process, accuracy and limitations, see [docs/SYNC-ENGINE.md](docs/SYNC-ENGINE.md).

---

**Built by Juan**

│ dashboard · speaker cards · sync panel · log             │
└──────────────────────────┬───────────────────────────────┘
                           │ main-thread API
┌──────────── UnisonEngine (Swift, no UI) ─────────────────┐
│ SyncEngine      timeline control, play/pause/seek, lead   │
│ DeviceMonitor   HAL listeners: hot-plug, rate/latency chg │
│ OutputUnit      one HAL IOProc per speaker                │
│ FileDecoder     AVAudioFile → ring (native rate)          │
│ SystemAudioTap  Core Audio process tap (system audio)     │
│ Calibrator      chirp + mic + matched filter              │
│ AccuracyModel   honest ± estimate per speaker / group     │
│ SettingsStore   per-device settings by UID (persistent)   │
└──────────────────────────┬───────────────────────────────┘
                           │ C API, lock-free atomics
┌──────────── SyncCore (C, real-time threads only) ────────┐
│ ring buffer indexed by absolute source frame              │
│ timeline anchor: "frame F is heard at host time H"        │
│ per-output render: latency comp + drift control + sinc    │
└───────────────────────────────────────────────────────────┘
```

**The shared clock is host time** (`mach_absolute_time`). Every CoreAudio device
timestamps its I/O against it, so it is the one clock all devices can be compared on.

**Per-device render (SyncCore).** Each speaker's IOProc receives the host time at
which its buffer goes to the hardware (`inOutputTime`). It adds that speaker's
total latency (driver-reported device + stream latency, plus calibration, minus user
trim) to get the instant the buffer will actually be *heard*. It then asks the
timeline which source frame belongs at that instant, so every device independently
plays the right sample for the right moment.

**Audio fidelity first.** Sync is achieved with timestamps, buffering and timing
control, never by degrading the signal:

- **Clock master: bit-perfect.** One speaker (wired preferred, at the source rate)
  drives the timeline. It receives the decoded samples unmodified: no resampling,
  no gain stage at 100 % volume, no fade at track start. Every other speaker follows
  its clock.
- **Same-clock siblings: bit-perfect too.** Devices that report the master's
  hardware clock domain (on this Mac, the built-in speakers and the headphone jack)
  have no drift to correct. They also play original samples, aligned to the nearest
  sample. If drift is measured anyway, the device falls back to resampling rather
  than slipping samples.
- **Sample-rate matching.** When playback starts, each speaker that supports the
  file's rate is switched to it, so it needs no rate conversion. Rates are restored
  when SyncWave quits, waiting for the HAL to confirm, and are repaired on the next
  launch after a crash. Loading a file never changes hardware settings.
- **Full channel count and resolution.** Up to 8 channels are carried untouched in
  32-bit float (24-bit-exact). A device with fewer channels than the file gets an
  ITU-R BS.775 downmix. Mono is never used unless the device is mono.
- **No dynamics processing.** There is no loudness, compression, limiting, EQ or
  dither. Digital volume below 100 % is shown in dB on the speaker card.
- **Honest per-speaker report.** Each card shows *Bit-perfect*, *Drift-corrected*,
  *Resampled X → Y kHz*, *Lossy Bluetooth link* or *Degraded (hands-free)*, with the
  reasons. It also notes what macOS does afterwards and SyncWave cannot bypass:
  Bluetooth codecs and the built-in speakers' own tuning.

**Drift (followers).** Each device's crystal runs slightly off nominal (about +6 ppm
here). The resampling step is fed forward from the HAL rate scalar, and a type-2
(PI) loop removes the remainder. The loop runs on a low-passed timing error with
gear shifting: fast for the first 1.5 s after locking, then a 3 s time constant.
Host-timestamp quantization (41.7 ns ticks) therefore never turns into jitter.
Errors above the re-lock threshold, such as a Bluetooth stack re-buffering,
trigger an instant re-lock with a de-click.

**Resampling (only where unavoidable).** Audio is converted once, from the source
rate straight to each device's clock. The kernel is a 192-tap Kaiser-windowed sinc
(β 13.5) with 2048 linearly interpolated phases and double-precision accumulation.
Its cutoff is 0.97 × the lower Nyquist. It costs 0.45 % of one core per stereo
output.

**Real-time safety.** The IOProcs are C: no allocation, no locks, no Swift runtime.
Parameters are atomics, and the timeline anchor is a seqlock.

## Measured: audio fidelity (`swift test`, FidelityTests / ClockSiblingTests)

The analyzer uses a Kaiser β 20 window over 65536 points, with THD+N measured over
10 Hz–20 kHz, excluding ±20 Hz around the tone. Its own floor on an ideal 32-bit
float sine is **−138.7 dB**. Simulated devices have crystals 20–150 ppm off,
imperfect HAL rate estimates, and host timestamps quantized to the real 41.7 ns
tick.

| Test | Result |
|---|---|
| Clock master, white noise, crystal 100 ppm off | **0 of 237,968 stereo frames differ** (bit-identical) |
| Same-clock sibling (speakers + headphone jack) | **0 mismatches**, 4.1 µs from master (< 1 sample) |
| False sibling (claims shared clock, drifts 20 ppm) | falls back to resampling, stays within 0.004 µs |
| Frequency response, 20 Hz–20 kHz, 5 rate pairs incl. drift | worst **±0.0003 dB** |
| THD+N, 997 / 6000 / 15000 Hz, 44.1↔48, 48→48, 96→44.1 | **−137.3 dB worst** (= analyzer floor) |
| Residual timing jitter of drift correction (steady state) | **0.6 ns rms** |
| Alias rejection, 23 kHz tone, 48 → 44.1 kHz | **−135 dB** |
| Channel separation, L-only signal | right channel **exactly 0.0** (master and follower) |
| 5.1 → 6-ch device / → stereo device | 6 channels bit-exact; ITU downmix exact to 1e-7 |

## Measured: synchronization

| Test | Result |
|---|---|
| Master + Bluetooth (248 ms, 44.1k, −60 ppm) + USB (3 ms, +150 ppm), interleaved callbacks | aligned within **0.03 ms** (incl. 1-sample measurement quantization) |
| 300 ppm clock error, rate scalar 40 ppm wrong, 25 s | error **−0.0004 ms**, 0 re-locks |
| Hardware: headphones (master) + speakers (sibling), 60 s, 48 kHz file | both **bit-perfect**, 0.000 / −0.007 ms, 0 resyncs, 0 underruns |
| Hardware: 44.1 kHz file | speakers switched 48 → 44.1 kHz, both bit-perfect; rates restored on exit |
| Hardware: matching off, 44.1 kHz file on 48 kHz speakers | labelled "Resampled 44.1 → 48 kHz", locked at 0.000 ms |
| Real playback, Bluetooth + built-in, 8 s | both locked, 0.000 ms timeline error, 0 underruns |
| ZEB-ASTRA 35 (Bluetooth): driver-reported latency | **82.5 ms** |
| ZEB-ASTRA 35: measured acoustic latency | **248.6 ms** (the driver under-reports by 166 ms) |
| Calibration repeatability within one stream session | spread 0.01–0.15 ms |
| Bluetooth latency across stream restarts | 248.6 / 253.0 / 252.6 / 250.0 ms (±2.2 ms) |
| Built-in speakers / wired headphones after calibration | residual ≈ 0 ± 1 ms |

## Limitations

- **Bluetooth.** Each Bluetooth speaker has its own codec and jitter buffer that the
  Mac cannot control, and its driver-reported latency is wrong. Without calibration
  expect ±45 ms (an echo). After calibration expect ±3–5 ms, because Bluetooth
  latency shifts by a few ms each time its stream restarts. SyncWave keeps streams
  open while a speaker is enabled, so calibration stays valid for the session.
  Recalibrate after a reconnect.
- **Several Bluetooth speakers at once** share one radio. Dropouts and sudden
  re-buffering are more likely. SyncWave detects them and re-locks, but it cannot
  prevent them.
- **Hands-free mode.** If any app opens a Bluetooth headset's microphone, the headset
  drops to 16 kHz hands-free mode with different latency. SyncWave warns about this and
  never uses a Bluetooth mic for calibration.
- **HDMI / DisplayPort TVs** add unreported video-processing delay. Calibrate them.
- **AirPlay** buffering is large and variable. Calibrate, and expect looser sync.
- **System-audio mode** delays everything by the slowest speaker's latency
  (~250 ms with Bluetooth), so video lip-sync will be off. It needs the "System Audio
  Recording" permission. It mutes the original output and excludes SyncWave itself, so
  there is no feedback loop.
- **Placement.** Calibration aligns sound at the Mac's microphone. Sound travels
  about 2.9 ms per metre, so use the per-speaker delay trim for listening positions
  far from the Mac.
- **Not verified end-to-end digitally.** Bit-perfection is proven inside SyncWave
  (the samples handed to Core Audio) and the hardware paths are confirmed from live
  stats. The device's own conversion after that (Float32 to the DAC's format,
  hardware volume) belongs to macOS and the driver and was not captured.
- **Built-in MacBook speakers** get Apple's speaker tuning (EQ and excursion
  protection) after SyncWave. No app can bypass it. Headphones and external DACs do
  not get it.
- **Bluetooth is lossy by design.** macOS re-encodes to AAC or SBC for the radio
  link, whatever SyncWave sends. The card says so.
- **Lossy files** (MP3/AAC) are played exactly as decoded. What the encoder removed
  cannot be recovered.
- **Integer sources deeper than 24 bit** are carried in 32-bit float (24-bit
  mantissa, ≈ −144 dBFS floor). SyncWave logs this when it happens.
- **Wired devices** on separate clocks are tracked continuously, but their absolute
  alignment relies on driver-reported latency (accurate to about 1 ms for built-in and
  USB).

## Files

- `Sources/SyncCore/` — real-time C core (`sync_core.h` documents the model)
- `Sources/UnisonEngine/` — engine, devices, decoding, tap, calibration, settings
- `Sources/Unison/` — SwiftUI app
- `Sources/unison-cli/` — diagnostics CLI
- `Tests/SyncCoreTests/` — fidelity (bit-exactness, response, THD+N, jitter, aliasing, separation, multichannel, CPU) and sync (alignment, drift, re-lock, clock siblings, clip timing, arrival detection) tests

Logs go to the unified log (subsystem `app.unison`; view them in Console.app) and to
the in-app log viewer.
