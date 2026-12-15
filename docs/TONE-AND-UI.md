# Tone controls and UI motion (15 Dec 2026)

## Where the tone stage sits, and why

- **Before the ring buffer** (in the decoder or tap) was rejected. The file decoder fills the 1 M-frame ring up to about 20 s ahead, so a slider move would be heard up to 20 s later.
- **Shrinking that look-ahead** would change buffering, which was ruled out.
- **Chosen:** each speaker's render callback, right after the audio is read from the shared timeline and before the output mapping. The user approved this insertion.
  - Changes to `sync_core.c` (20 diff lines): an `SCTone *` per output, the setter `sc_output_set_tone`, one `sc_tone_process` call, a redesign on rate change (in `sc_output_configure`, while the stream is stopped) and a `tone_active` stat.
  - Unchanged: timing math, latency compensation, anchors, drift loop, buffering, routing and device handling.
- Test tones and calibration probes are mixed in after the tone stage, so calibration is unaffected.
- Module: `Sources/SyncCore/sc_tone.c` and `include/sc_tone.h`.

## Design

| Band | Filter | Range |
|---|---|---|
| Bass | RBJ low shelf, 120 Hz, Q 0.707 | −12 to +12 dB, 0.5 dB steps |
| Mid | RBJ peaking, 1 kHz, Q 0.7 | −12 to +12 dB |
| Treble | RBJ high shelf, 6 kHz, Q 0.707 | −12 to +12 dB |

- **Processing:** minimum-phase biquads with 64-bit state, and no look-ahead or buffering.
- **Smoothing:** parameters glide with a 30 ms time constant, and coefficients update every 32 frames.
- **Thread safety:** there is no allocation on the audio thread, and parameters pass through atomics.
- **Rate handling:** every speaker uses the same parameters, with filters designed for its own sample rate.
- **Prevent clipping** (on by default): the level is lowered by the response's peak boost.
  - It drops in 2 ms, before a boost can rise, and recovers in 30 ms.
  - It only acts while something is boosted. It is not normalisation.
- **Bypass:** when the controls are off, or all bands are at 0 dB with no headroom gain, the samples are not touched.
- **Signal path:** when tone is active, the speaker's signal path shows the tone settings and is not graded bit-perfect.

## Measured (`swift test`: 27 of 27 pass, 9 of them new)

| Check | Result |
|---|---|
| Off, or on and flat (module) | 0 of 96,000 samples changed |
| Off, or on and flat, in the render path (clock master) | 0 mismatched frames, still bit-perfect |
| Bass ±12 | 40 Hz ±11.80, 120 Hz ±6.00, 1 kHz 0.00, 15 kHz 0.00 dB |
| Mid ±12 | 1 kHz ±12.00, 120 Hz ±0.46, 6 kHz ±0.78 dB |
| Treble ±12 | 15 kHz ±11.91, 6 kHz ±6.00, 1 kHz ±0.01 dB |
| Measured vs designed response | within 0.01 dB |
| THD+N (+6/−3/+6 dB, 997 Hz) | −138.2 dB |
| Clipping (all +12 dB, full-scale 60 Hz and 1 kHz, prevent clipping on) | Peak 0.999. A first version peaked at 1.0227 and was fixed. |
| Added latency | 0 samples (the impulse response starts in the same sample) |
| Group delay, all +12 dB | 1.353 ms at 60 Hz, 0.287 ms at 1 kHz, 0.01 ms at 10 kHz. Same at 44.1 and 48 kHz. |
| Two speakers, 48 kHz and 44.1 kHz, different clocks, bass +6 / treble −6 | Same gain on both (+4.01 dB at 100 Hz). Inter-speaker offset 0.0007 ms with tone on vs 0.0008 ms off. Resyncs 0 in both cases. |
| Slider jump from 0 to +12 dB during playback | Largest sample step 0.0052, below a steady sine's 0.0208: no click |
| CPU | 10 s of stereo 48 kHz in 3.9 ms (0.04 % of one core) per speaker |
| Existing sync and fidelity tests | all pass (bit-perfect master, followers within 0.03 ms, drift, relock, siblings, resampler THD+N −137 dB) |

### On the real speakers (ZEB-ASTRA 35 + Zebronics, live relay)

- Tone was turned on, bass dragged to +6.5 dB and treble to −3.5 dB during playback.
- Underruns stayed at 631 and 625 and re-locks at 1 and 0 (unchanged), with both speakers locked at a 0.00 ms timeline error.
- The panel showed "Level lowered 6.5 dB to prevent clipping", and the signal path listed the tone settings.

### Not tested

- An acoustic Verify sync with tone on. The probes bypass the tone stage by design, and the identical group delay on all speakers is proven in simulation.
- Long sessions (over 10 minutes) with tone on.
- Wired + wired hardware (only one wired output was connected).
- A listening comparison.

## Per-speaker tone and presets (added 15 Dec 2026)

- **Per-speaker tone:** each speaker card has a collapsible Tone row with its own on/off switch, Bass/Mid/Treble sliders (−12 to +12 dB, 0.5 dB steps), per-band reset and Reset.
  - It is added per band on top of the general tone, and the combined gain is clamped to ±18 dB.
  - It works on its own when the general tone is off.
  - It is saved per speaker (by device UID), and older saved settings load with it off.
- **Same filter cascade:** the speaker's gains are summed with the general gains before the filters are designed. It is still the same three biquads, so there is no extra processing, latency or CPU.
  - It lives entirely in `sc_tone.c` (`sc_tone_set_local`). `sync_core.c` was not changed again.
- **Clipping protection:** Prevent clipping (the general setting, on by default) covers the combined response on every speaker.
- **Bypass:** when both layers are off or flat, the speaker stays bit-exact.
- **Presets (general tone):** Flat, Bass Boost, Bass Reducer, Vocal, Treble Boost, Treble Reducer, Loudness, Warm, Bright, Spoken Word and Late Night.
  - A preset sets the gains only.
  - Moving a slider afterwards shows "Custom".
- **Tests (31 of 31 pass):**
  - Speaker +6 bass / −4 treble on top of general +3 bass measured within 0.02 dB of design: +8.87 dB at 40 Hz, −3.98 dB at 15 kHz.
  - A speaker with its own tone off got exactly the general response.
  - A speaker's tone alone (general off) gave +6.00 dB at 1 kHz for +6 mid.
  - Off and flat stay bit-exact.
  - Every preset with Prevent clipping stays at or below 0 dB peak.
  - Old settings load.

## Sound presets (updated 15 Dec 2026)

The built-in presets are real filter settings: the same three biquads, with these gains in dB.

| Preset | Bass | Mid | Treble | Level lowered by Prevent clipping |
|---|---|---|---|---|
| Flat | 0 | 0 | 0 | 0 (bypassed, bit-exact) |
| Deep Bass | +7 | −1 | +2 | 6.99 dB |
| Bass Boost | +5 | 0 | +1 | 5.00 dB |
| Hip-Hop | +5 | +2 | +3 | 5.00 dB |
| EDM | +4 | 0 | +5 | 5.00 dB |
| Rock | +4 | +2 | +4 | 4.00 dB |
| Pop | +3 | +2 | +3 | 3.00 dB |
| Vocal Clarity | −1 | +5 | +3 | 5.00 dB |
| Acoustic | +2 | +3 | +4 | 4.00 dB |
| Classical | +2 | +2 | +3 | 3.00 dB |
| Jazz | +3 | +2 | +2 | 3.00 dB |
| Warm | +3 | +2 | −2 | 3.00 dB |
| Bright | −1 | +1 | +6 | 6.00 dB |
| Soft | +2 | +1 | −3 | 2.00 dB |
| R&B | +4 | +2 | +2 | 4.00 dB |
| Cinematic | +5 | +1 | +4 | 5.00 dB |

- **Choosing a preset:** the sliders and the audio glide to it over 0.35 s (ease-in-out, 60 steps a second), and the DSP smooths every step as well. Reset to Flat glides the same way.
  - A slider grabbed mid-glide takes over at once.
- **Gains only:** a preset changes the three gains. Tone on/off and Prevent clipping stay as set.
- **Preset label:**
  - The panel shows the active preset's name.
  - After a slider is moved it shows "Rock (edited)", and moving back to Rock's values shows "Rock" again.
  - Values that match no preset show "Custom".
- **Your presets:** "Save Current as Preset…" stores the current gains under a name, and saving under the same name replaces it.
  - Built-in names are reserved.
  - Saved presets appear under "Your presets" and can be deleted.
  - They are stored in the app settings; older settings load with none.
- **Clipping:** with Prevent clipping on, the level is lowered by the response's peak boost.
  - Measured through the real filters on full-scale sines at 40 Hz, 120 Hz, 1 kHz, 6 kHz and 15 kHz, every preset peaked at or below 0.9988.
  - Each response matched its design to within 0.001 dB.
- **Unchanged:** latency (no added delay; the same filters as before) and the sync engine.
- **Tests:** 34 of 34 pass.

## UI motion

These changes touch the UI files only.

- **Shared timing (`Motion` in `Theme.swift`):**
  - layout changes: `smooth` 0.32 s, no bounce;
  - small state changes: 0.2 s;
  - hover: 0.16 s ease-out.
- **Transitions:**
  - speaker cards expand and collapse when toggled;
  - cards fade and glide on connect, disconnect and re-sort;
  - the error banner slides in;
  - the File/System content crossfades;
  - play and stop ease between states;
  - the quality badge updates its values smoothly;
  - calibration results, warnings and the Tone panel fade in.
- **Hover:** cards get a subtle azure edge.
- **Fewer redraws:** polled values (position, live delay, log, verification) are published only when they change.
- **What drives the animations:** speaker layout animations follow a key that changes only when cards appear, leave or open, not on every meter tick.
- **Audio thread:** untouched by the UI.
