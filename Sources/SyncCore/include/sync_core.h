// SyncCore — the real-time part of Unison.
//
// Everything that runs on CoreAudio's I/O threads lives here, in plain C, so the
// render path never touches the Swift runtime (no ARC, no allocation, no locks).
//
// Model
// -----
// * One SCEngine holds the decoded source audio at its ORIGINAL sample rate and
//   channel count (32-bit float, a single-producer ring indexed by absolute source
//   frame) and the *timeline*: an anchor saying "source frame F is heard at host
//   time H". Host time (mach_absolute_time) is the clock every device timestamps
//   against, so it is how all devices are compared.
// * One SCOutput per physical device. Its HAL IOProc gets the host time at which
//   its buffer goes to the hardware, adds the device's presentation latency, and
//   asks the timeline which source frame must be heard at that instant.
// * Fidelity: one output can be the CLOCK MASTER. When its device runs at the source
//   rate, it copies source samples unmodified (bit-perfect) and the timeline follows
//   ITS crystal. Only the other ("follower") outputs resample, with a 128-tap
//   windowed sinc, to follow their own clocks (drift correction) or a different
//   device rate. No compression, normalization, dither or EQ anywhere.
// * SCCapture records a microphone with host timestamps for acoustic calibration.
#pragma once
#include <stdint.h>
#include <stdbool.h>
#include <CoreAudio/CoreAudio.h>

CF_ASSUME_NONNULL_BEGIN

#define SC_TAPS 192
#define SC_PHASES 2048
#define SC_MAX_FRAMES 8192
#define SC_MAX_CH 8

typedef struct SCEngine SCEngine;
typedef struct SCOutput SCOutput;
typedef struct SCCapture SCCapture;

// ---- time -------------------------------------------------------------------
int64_t sc_host_to_ns(uint64_t host);
int64_t sc_now_ns(void);

// ---- engine (ring + timeline) ----------------------------------------------
SCEngine *_Nullable sc_engine_create(uint32_t capacity_pow2);
void sc_engine_destroy(SCEngine *e);
/// Not real-time safe. Caller must have stopped playback (and the producer).
void sc_engine_reset(SCEngine *e, double src_rate, int64_t start_frame, uint32_t channels);
double sc_engine_src_rate(const SCEngine *e);
uint32_t sc_engine_channels(const SCEngine *e);
uint32_t sc_engine_capacity(const SCEngine *e);
/// Stereo downmix used only for devices with fewer channels than the source.
/// `matrix` is 2 x SC_MAX_CH (row 0 = left, row 1 = right). Not real-time safe.
void sc_engine_set_downmix(SCEngine *e, const float *matrix);

/// Start (or resume) playback: source frame `frame` is heard at `host_ns`.
void sc_engine_start(SCEngine *e, int64_t frame, int64_t host_ns);
/// Freeze the timeline at the position heard at `host_ns`; outputs fade out.
double sc_engine_pause(SCEngine *e, int64_t host_ns);
bool sc_engine_is_playing(const SCEngine *e);
/// Source position (frames) heard at `host_ns` (frozen position when paused).
double sc_engine_position_at(const SCEngine *e, int64_t host_ns);

// producer side (file decoder thread)
int64_t sc_engine_write_head(const SCEngine *e);
/// Frames the producer may write without overwriting audio still needed.
int64_t sc_engine_writable(const SCEngine *e, int64_t guard_frames);
/// Write `n` frames of `nch` deinterleaved channels (nch must equal the reset channel count).
void sc_engine_write(SCEngine *e, const float *const _Nonnull *_Nonnull chans, uint32_t nch, uint32_t n);
void sc_engine_set_end_frame(SCEngine *e, int64_t end_frame);
int64_t sc_engine_end_frame(const SCEngine *e);

// live (system audio tap) mode: the tap IOProc is the producer and moves the
// anchor itself: the frame captured at host time T is heard at T + delay.
void sc_engine_set_live(SCEngine *e, bool live, int64_t delay_ns);
void sc_engine_set_live_delay(SCEngine *e, int64_t delay_ns);
uint32_t sc_engine_live_overruns(const SCEngine *e);
AudioDeviceIOProc sc_tap_ioproc_ptr(void);

// ---- outputs -----------------------------------------------------------------
typedef enum {
    SC_STATE_IDLE = 0,       // not playing
    SC_STATE_LOCKED = 1,     // |error| < 0.25 ms
    SC_STATE_CONVERGING = 2, // slewing towards the timeline
    SC_STATE_UNDERRUN = 3,   // source audio was not available in time
} SCState;

typedef enum {
    SC_PATH_IDLE = 0,
    SC_PATH_BITPERFECT = 1,  // source samples copied unmodified (clock master)
    SC_PATH_RESAMPLED = 2,   // windowed-sinc interpolation (drift and/or rate)
} SCPath;

typedef enum {
    SC_MAP_DIRECT = 0,       // each source channel to the same device channel
    SC_MAP_DUAL_MONO = 1,    // mono source on both front channels
    SC_MAP_DOWNMIX = 2,      // multichannel source folded to stereo (ITU-R BS.775)
    SC_MAP_MONO_DEVICE = 3,  // device has a single channel
} SCMapping;

typedef struct {
    float error_ms;       // timeline error at last callback (before correction)
    float drift_ppm;      // device clock vs host clock, from the HAL rate scalar
    float correction_ppm; // extra rate correction applied by the controller
    float peak_l, peak_r; // post-gain output peaks of last callback
    uint32_t resyncs;     // hard re-locks (jumps) since creation
    uint32_t underruns;   // callbacks that lacked source audio
    uint32_t callbacks;
    uint32_t frames_per_callback;
    uint32_t device_channels;
    int64_t last_callback_ns;
    int32_t state;
    int32_t path;         // SCPath of the last playing callback
    int32_t mapping;      // SCMapping of the last callback
    bool is_master;
    bool clock_sibling;     // set as sharing the master's hardware clock
    bool sibling_fallback;  // ...but measured drift, so it is resampled instead
    bool tone_active;       // tone control processed the last callback (not bypassed)
} SCOutputStats;

SCOutput *_Nullable sc_output_create(SCEngine *e, double device_rate);
void sc_output_destroy(SCOutput *o);
/// Not real-time safe: call while the IOProc is stopped (rebuilds the kernel).
void sc_output_configure(SCOutput *o, double device_rate);
/// Total presentation latency to compensate: device-reported + calibration - user delay.
void sc_output_set_compensation_ns(SCOutput *o, int64_t ns);
int64_t sc_output_compensation_ns(const SCOutput *o);
void sc_output_set_gain(SCOutput *o, float gain);
/// Make this output the timeline's clock (at most one). Bit-perfect when its device
/// rate equals the source rate; otherwise it behaves like a follower.
void sc_output_set_master(SCOutput *o, bool master);
/// Mark an output as driven by the same hardware clock as the master (same clock
/// domain, same rate). It then also plays original samples, aligned to the nearest
/// sample. If drift is nevertheless measured, it falls back to resampling.
void sc_output_set_clock_sibling(SCOutput *o, bool sibling);
/// Attach a tone-control stage (sc_tone.h) to this output; NULL detaches. Call only
/// while the output's stream is stopped (or before it starts). Not owned by the output.
struct SCTone;
void sc_output_set_tone(SCOutput *o, struct SCTone *_Nullable t);
/// Controller tuning: callbacks to absorb an error, max rate correction (ppm),
/// error beyond which we jump instead of slewing (ms).
void sc_output_set_controller(SCOutput *o, double slew_seconds, double max_ppm, double jump_ms);
/// Schedule a mono clip (at the device's nominal rate) so that its first sample
/// is *heard* at `start_ns`, using this output's current compensation. The
/// memory must stay valid until the clip has played. Independent of playback.
void sc_output_schedule_clip(SCOutput *o, const float *_Nullable samples, uint32_t len, int64_t start_ns, float gain);
void sc_output_get_stats(const SCOutput *o, SCOutputStats *out);
AudioDeviceIOProc sc_output_ioproc_ptr(void);

/// For tests: run one render cycle as if called by the HAL.
OSStatus sc_output_render(SCOutput *o, uint64_t out_host_time, double rate_scalar,
                          AudioBufferList *out_data);

// ---- microphone capture ---------------------------------------------------------
SCCapture *_Nullable sc_capture_create(uint32_t capacity_frames, double rate);
void sc_capture_destroy(SCCapture *c);
void sc_capture_arm(SCCapture *c);   // clears and starts recording
void sc_capture_disarm(SCCapture *c);
uint32_t sc_capture_length(const SCCapture *c);
const float *sc_capture_data(const SCCapture *c);
/// Host time (ns) at which sample 0 was captured (HAL input timestamp), 0 if none.
int64_t sc_capture_first_ns(const SCCapture *c);
uint32_t sc_capture_glitches(const SCCapture *c);
/// Host time (ns) at which capture sample `index` (fractional) was recorded, from the
/// per-block HAL timestamps (follows the microphone's real clock, survives dropouts).
double sc_capture_time_ns(const SCCapture *c, double index);
AudioDeviceIOProc sc_capture_ioproc_ptr(void);

CF_ASSUME_NONNULL_END
