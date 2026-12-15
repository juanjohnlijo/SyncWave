// Three-band tone control (bass / mid / treble). Separate from the sync engine:
// it only transforms a block of samples in place and keeps no timing state.
//
// Filters: RBJ minimum-phase biquads, double-precision state.
//   Bass   low shelf,  120 Hz, Q 0.707 (no overshoot)
//   Mid    peaking,      1 kHz, Q 0.7 (about 0.5–2 kHz)
//   Treble high shelf,   6 kHz, Q 0.707
// No look-ahead, no buffering: zero added latency (a minimum-phase filter only adds
// frequency-dependent group delay, measured in the tests).
//
// Bypass: when disabled (or all gains 0 dB with headroom off) and the smoothed gains
// have settled at 0, sc_tone_process() returns false and does not touch the samples.
// Parameter changes are smoothed (30 ms) so sliders never click.
#pragma once
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct SCToneParams SCToneParams;   // shared by all speakers
typedef struct SCTone SCTone;               // per-stream filter state

#define SC_TONE_MAX_DB 12.0f

SCToneParams *_Nullable sc_tone_params_create(void);
void sc_tone_params_destroy(SCToneParams *_Nullable p);
/// Any thread. Gains are clamped to ±SC_TONE_MAX_DB. `headroom`: lower the level by
/// the response's peak boost so boosts can never clip.
void sc_tone_params_set(SCToneParams *_Nonnull p, bool enabled, float bass_db, float mid_db, float treble_db, bool headroom);

/// Not real-time safe (allocates).
SCTone *_Nullable sc_tone_create(const SCToneParams *_Nonnull p, double rate);
void sc_tone_destroy(SCTone *_Nullable t);
/// Attach this speaker's own gains (added per band to the general ones, combined sum
/// clamped to ±18 dB). `local` must outlive `t`. Any thread; NULL detaches.
void sc_tone_set_local(SCTone *_Nonnull t, const SCToneParams *_Nullable local);
/// Not real-time safe: call while the stream that uses `t` is stopped.
void sc_tone_set_rate(SCTone *_Nonnull t, double rate);
void sc_tone_reset(SCTone *_Nonnull t);

/// Real-time safe. Processes `n` frames of `nch` planar channels in place.
/// Returns false (samples untouched) when fully bypassed.
bool sc_tone_process(SCTone *_Nonnull t, float *_Nonnull const *_Nonnull ch, uint32_t nch, uint32_t n);

/// Magnitude response (dB) of the settled filters at `hz` for the given gains, including
/// the headroom gain. Not real-time; for tests and UI.
double sc_tone_response_db(double rate, float bass_db, float mid_db, float treble_db, bool headroom, double hz);
/// Headroom gain (dB, <= 0) applied for these gains at this rate.
double sc_tone_headroom_db(double rate, float bass_db, float mid_db, float treble_db);

#ifdef __cplusplus
}
#endif
