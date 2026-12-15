# SyncWave synchronization engine: review, plan and results

## 1. What exists (reviewed 15 Dec 2026)

| Area | Implementation | File |
|---|---|---|
| Common clock | One host-time (`mach_absolute_time`, ns) timeline. The source position is anchored as "frame F is heard at host time T". | `sync_core.c` (`anchor_*`) |
| Per-device output | One Core Audio HAL IOProc per speaker. Each callback gets the HAL's own output timestamp, so scheduling is hardware-timed. No software timers. | `OutputUnit.swift`, `sync_core.c` (`render`) |
| Latency compensation | Each speaker's buffer is rendered for `outputTime + compensation`. Compensation = driver latency + safety offset + stream latency + measured calibration + user trim. The slowest speaker sets the start lead. | `SyncEngine.compensationMs`, `render` |
| Clock master / bit-perfect | One wired speaker plays the original samples unchanged. Devices on the same hardware clock domain are "clock siblings", also bit-perfect, with automatic fallback if they slip. | `updateClockMaster`, `render` |
| Drift correction | Each follower's real clock rate is estimated from its HAL timestamps (`mRateScalar`). Plus a type-2 PI loop on the low-passed timeline error, with gear shifting (0.25 s, then 1/3/8 s). The resampler is a 192-tap, 2048-phase Kaiser sinc; THD+N −137 dB. Errors above the re-lock threshold re-align once, with a de-click. | `render`, `sc_output_set_controller` |
| Buffers | Each device reads independently from a shared 1 M-frame ring. Live mode has an adaptive safety buffer (grows by 20 ms after real underruns, ignoring start-up). | `SyncEngine.tick` |
| Acoustic calibration | Sequential exponential-sweep probes. The microphone input is host-timestamped. An analytic matched filter finds the earliest strong arrival (direct sound, not reflections). Median of 3 probes. | `Calibrator.swift` |
| Monitoring | Per speaker: timeline error, clock drift ppm, correction ppm, underruns, re-locks, signal path. Group accuracy comes from a per-transport model or the calibration spread. | `SyncAccuracy.swift`, UI |

Native APIs used: Core Audio HAL (`AudioDeviceCreateIOProcID`, device latency, safety offset and stream latency properties, clock domain, nominal and actual sample rate), host time, Core Audio process taps (macOS 14.2+), and an AudioServerPlugIn (the SyncWave loopback device). AVAudioEngine and timers are not used for timing.

## 2. Gaps found

1. **Calibration was not verified.** A correction was applied, but nothing measured whether the speakers then lined up. Requirement 6.6 was not met.
2. **The probe was too weak for quiet speakers.** The 0.15 s, 500–7000 Hz sweep was below the detection threshold on Zebronics (SNR 9–10 dB vs the 12 dB gate) on every run. So that speaker was never calibrated.
3. **No measurement uncertainty.** Only the min–max spread was kept. There was no standard error, no outlier rejection, and measured and estimated parts were not separated.
4. **Bluetooth streams were restarted needlessly.** Every Play in system mode, and every resume after calibration, stopped and restarted every speaker's HAL stream, even when no format changed. Bluetooth latency shifts by a few ms whenever its stream restarts, so this quietly invalidated a fresh calibration.
5. **No frequency-dependent delay check.** Speaker DSP, crossovers and bass ports delay low and high frequencies differently. That was never looked at.
6. **No echo or comb-filter analysis** of what the remaining offset means audibly.
7. **No calibration profiles** for different listening positions.

## 3. Plan (modules touched)

- `Calibrator.swift`:
  - longer, louder, wider probe sweep;
  - robust noise-floor SNR;
  - 4 probes with outlier rejection, keeping the median and standard error;
  - per-band (low/mid/high) arrival times;
  - a verification pass that re-measures every speaker with the new compensation, applies a second correction if a real residual remains, and re-verifies;
  - a "Verify sync" mode that only measures.
- `OutputUnit.swift`: rebuild the resampler, and restart the stream, only when the source or device rate actually changed. A forced Resync still restarts.
- `SyncAccuracy.swift`:
  - a measured group offset with uncertainty;
  - the estimated Bluetooth restart term, applied only after a stream restart since verification;
  - echo and comb-filter interpretation.
- `Settings.swift`: verification records; named calibration profiles.
- UI (existing Synchronization panel only): verification summary, "Verify sync" button, profile menu.

Unchanged: the render path, resampler, drift loop and fidelity behaviour.

## 4. Results

### Simulated and analytic tests (`swift test`: 18 of 18 pass)

| Test | Result |
|---|---|
| Clock master, bit-perfect | 0 of 237,968 frames differ |
| Followers vs master (simulated clocks) | within 0.03 ms. Drift −0.0004 ms after a long run. Relock passes. |
| Clock sibling | 0 mismatched samples, 4.1 µs offset |
| Resampler (fidelity) | THD+N ≤ −137.3 dB; ±0.0003 dB response; alias rejection −135 dB |
| Quiet-speaker probe detection (new) | Old probe: SNR 10.0 dB, rejected. New probe: SNR 15.8 dB, timing error ≤ 0.025 ms. |
| Per-band delay (new) | A 3.00 ms bass delay measured as 3.01 ms; mids and treble 0.00 |
| Mic timing over 30 s, 60 ppm clock, one dropped block (new) | Per-block mapping error 0.000 ms. The old method's error was 8.9 ms. |
| Outlier rejection (new) | One 31 ms outlier among 10 ms probes rejected |

### Hardware, 15 Dec 2026

Setup: ZEB-ASTRA 35 and Zebronics (both Bluetooth, AAC/SBC, 44.1 kHz), plus the MacBook Pro speakers (wired). MacBook Pro microphone, ordinary room. Audio relayed live through the SyncWave device.

| Measurement | Result |
|---|---|
| Measurement noise (MacBook Pro speakers, wired) | Probes repeat within ±0.01 ms; s.e. 0.05 ms (floor) |
| Zebronics detectability | Old probe: never heard (SNR 9–10 dB, every run). New probe: SNR 17–22 dB, every probe. |
| Bluetooth latency within one pass (3–4 probes in 4 s) | usually within 0.3–1.4 ms |
| Bluetooth latency state jumps | Both speakers sometimes jump by about 10.8–11.7 ms, within seconds, then jump back. Seen in 5 of 6 runs. The jump size did not change when the Mac's buffer went from 512 to 256 frames, so it is not SyncWave's or the HAL's buffer. It happens inside the Bluetooth link or the speakers. |
| Re-roll after a stream restart (app relaunch or Bluetooth reconnect) | ZEB-ASTRA 35: 2–3 ms. Zebronics: up to 22 ms. |
| Best verified inter-speaker offset | 0.28 ms, with each speaker's own state jumps giving ±5.4 ms |
| Worst observed | 10.4 ms (verification made right after Zebronics reconnected, before correction) |
| About 4 minutes after calibration (continuous playback, no restarts) | Speakers within 4.55 ± 4.40 ms. Zebronics had moved +1.35 ms. ZEB-ASTRA 35's two states read +1.6 and +10.2 ms; ±5.4 ms around 0 was expected, so its centre moved about +5 ms. Its I/O buffer size was changed back from 256 to 512 frames after calibration, which may have contributed. |

What that means: with these two Bluetooth speakers, SyncWave can align their average latency to within a fraction of a millisecond. But each speaker spends part of the time in a second latency state about 11 ms away, and nothing on the Mac can see when that happens. Calibration therefore now aligns each unstable speaker to the middle of its measured range, so the error at any moment is at most about ±6 ms. That is within the precedence-effect fusion zone (heard as one source, no echo). It is not the sub-millisecond lock wired speakers get.

### Changes made because of these measurements

- Instability detection. Every probe's absolute latency is kept, across all passes. If a speaker's confirmed values span more than 3 ms, it is aligned to the midpoint and its uncertainty includes ± half the range.
- The estimate after a Bluetooth restart was raised from ±4 ms to ±10 ms (22 ms observed on Zebronics). It is still labelled as an estimate.
- Per-probe values are logged for diagnosis.

### Not tested on hardware (no devices available)

- Two or more wired devices (only one wired output was connected). Covered by the simulated multi-clock tests.
- Different-rate devices on hardware in this session. Covered earlier: 44.1 and 48 kHz files on the headphones and speakers, rate matching, and resampling at 44.1 → 48 kHz, locked.
- Extended sessions longer than a few minutes, after these changes.

### Limits that remain

- Bluetooth state jumps can only be followed by measuring all the time. With music playing, the microphone hears all the speakers playing the same signal, which cannot be told apart by correlation alone. That would need inaudible per-speaker pilot signals, which add something to the audio and would break the fidelity rule. It is not done.
- Alignment holds at the microphone. Each metre of path difference elsewhere adds 2.9 ms.
- A single delay per speaker cannot equalise speaker-internal, frequency-dependent delays. These are reported (bass, mid and treble arrival) but not corrected.
- Fidelity is unchanged by this work: the render path and resampler were not modified.
