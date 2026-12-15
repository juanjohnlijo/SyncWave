#include "sync_core.h"
#include "sc_tone.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <mach/mach_time.h>

// ============================================================================
// Time
// ============================================================================
static mach_timebase_info_data_t g_tb;
static inline void tb_init(void) {
    if (g_tb.denom == 0) mach_timebase_info(&g_tb);
}
int64_t sc_host_to_ns(uint64_t host) {
    tb_init();
    if (g_tb.numer == g_tb.denom) return (int64_t)host;
    return (int64_t)(((__uint128_t)host * g_tb.numer) / g_tb.denom);
}
int64_t sc_now_ns(void) { return sc_host_to_ns(mach_absolute_time()); }

// ============================================================================
// Engine: ring buffer + timeline
// ============================================================================
struct SCEngine {
    float *buf[SC_MAX_CH];
    uint32_t cap, mask;
    _Atomic uint32_t nch;
    _Atomic int64_t write_head;   // next frame to be written (absolute)
    _Atomic int64_t base;         // first frame written since reset
    _Atomic int64_t end_frame;    // INT64_MAX until EOF
    _Atomic double src_rate;
    float downmix[2][SC_MAX_CH];

    // Timeline anchor. Readers use a seqlock; writers (main thread, clock-master
    // IOProc, tap IOProc) serialize with a lock the real-time side only *tries*.
    atomic_flag wlock;
    _Atomic uint32_t seq;
    _Atomic int64_t a_frame;
    _Atomic int64_t a_host;
    _Atomic uint32_t epoch;       // bumps on start/pause/reset: master must relock
    _Atomic int64_t gate_frame;   // frames before this are silent (start point)
    _Atomic bool gate_fade;       // short fade-in after the gate (resume/seek only)
    _Atomic bool playing;
    _Atomic double frozen_pos;

    // live (system tap) producer
    _Atomic bool live;
    _Atomic int64_t live_delay;
    _Atomic uint32_t live_overruns;
    float tap[SC_MAX_CH][SC_MAX_FRAMES];
};

static void anchor_store(SCEngine *e, int64_t frame, int64_t host) {
    uint32_t s = atomic_load_explicit(&e->seq, memory_order_relaxed);
    atomic_store_explicit(&e->seq, s + 1, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    atomic_store_explicit(&e->a_frame, frame, memory_order_relaxed);
    atomic_store_explicit(&e->a_host, host, memory_order_relaxed);
    atomic_store_explicit(&e->seq, s + 2, memory_order_release);
}
static void wlock_spin(SCEngine *e) { while (atomic_flag_test_and_set_explicit(&e->wlock, memory_order_acquire)) {} }
static bool wlock_try(SCEngine *e) { return !atomic_flag_test_and_set_explicit(&e->wlock, memory_order_acquire); }
static void wlock_release(SCEngine *e) { atomic_flag_clear_explicit(&e->wlock, memory_order_release); }

static void anchor_read(const SCEngine *e, int64_t *frame, int64_t *host) {
    for (int tries = 0; tries < 64; tries++) {
        uint32_t s1 = atomic_load_explicit(&e->seq, memory_order_acquire);
        if (s1 & 1) continue;
        int64_t f = atomic_load_explicit(&e->a_frame, memory_order_relaxed);
        int64_t h = atomic_load_explicit(&e->a_host, memory_order_relaxed);
        atomic_thread_fence(memory_order_acquire);
        uint32_t s2 = atomic_load_explicit(&e->seq, memory_order_relaxed);
        if (s1 == s2) { *frame = f; *host = h; return; }
    }
    *frame = atomic_load(&e->a_frame);
    *host = atomic_load(&e->a_host);
}

SCEngine *sc_engine_create(uint32_t capacity_pow2) {
    tb_init();
    uint32_t cap = 1;
    while (cap < capacity_pow2) cap <<= 1;
    SCEngine *e = calloc(1, sizeof(SCEngine));
    if (!e) return NULL;
    e->cap = cap;
    e->mask = cap - 1;
    for (int c = 0; c < SC_MAX_CH; c++) e->buf[c] = calloc(cap, sizeof(float));
    atomic_flag_clear(&e->wlock);
    atomic_store(&e->end_frame, INT64_MAX);
    atomic_store(&e->src_rate, 48000.0);
    atomic_store(&e->nch, 2);
    e->downmix[0][0] = 1; e->downmix[1][1] = 1;
    return e;
}

void sc_engine_destroy(SCEngine *e) {
    if (!e) return;
    for (int c = 0; c < SC_MAX_CH; c++) free(e->buf[c]);
    free(e);
}

void sc_engine_reset(SCEngine *e, double src_rate, int64_t start_frame, uint32_t channels) {
    if (channels < 1) channels = 1;
    if (channels > SC_MAX_CH) channels = SC_MAX_CH;
    atomic_store(&e->playing, false);
    atomic_store(&e->live, false);
    atomic_store(&e->src_rate, src_rate);
    atomic_store(&e->nch, channels);
    atomic_store(&e->base, start_frame);
    atomic_store(&e->write_head, start_frame);
    atomic_store(&e->end_frame, INT64_MAX);
    atomic_store(&e->gate_frame, start_frame);
    atomic_store(&e->gate_fade, start_frame > 0);
    atomic_store(&e->frozen_pos, (double)start_frame);
    atomic_store(&e->live_overruns, 0);
    wlock_spin(e);
    anchor_store(e, start_frame, 0);
    atomic_fetch_add(&e->epoch, 1);
    wlock_release(e);
}

double sc_engine_src_rate(const SCEngine *e) { return atomic_load(&e->src_rate); }
uint32_t sc_engine_channels(const SCEngine *e) { return atomic_load(&e->nch); }
uint32_t sc_engine_capacity(const SCEngine *e) { return e->cap; }

void sc_engine_set_downmix(SCEngine *e, const float *m) {
    for (int r = 0; r < 2; r++)
        for (int c = 0; c < SC_MAX_CH; c++) e->downmix[r][c] = m[r * SC_MAX_CH + c];
}

void sc_engine_start(SCEngine *e, int64_t frame, int64_t host_ns) {
    wlock_spin(e);
    anchor_store(e, frame, host_ns);
    atomic_store(&e->gate_frame, frame);
    atomic_store(&e->gate_fade, frame > 0);
    atomic_store(&e->frozen_pos, (double)frame);
    atomic_fetch_add(&e->epoch, 1);
    atomic_store_explicit(&e->playing, true, memory_order_release);
    wlock_release(e);
}

double sc_engine_position_at(const SCEngine *e, int64_t host_ns) {
    if (!atomic_load_explicit(&e->playing, memory_order_acquire))
        return atomic_load(&e->frozen_pos);
    int64_t f, h;
    anchor_read(e, &f, &h);
    return (double)f + (double)(host_ns - h) * 1e-9 * atomic_load(&e->src_rate);
}

double sc_engine_pause(SCEngine *e, int64_t host_ns) {
    wlock_spin(e);
    double pos = sc_engine_position_at(e, host_ns);
    double gate = (double)atomic_load(&e->gate_frame);
    if (pos < gate) pos = gate;
    atomic_store(&e->frozen_pos, pos);
    atomic_store_explicit(&e->playing, false, memory_order_release);
    atomic_fetch_add(&e->epoch, 1);
    wlock_release(e);
    return pos;
}

bool sc_engine_is_playing(const SCEngine *e) { return atomic_load(&e->playing); }
int64_t sc_engine_write_head(const SCEngine *e) { return atomic_load(&e->write_head); }

int64_t sc_engine_writable(const SCEngine *e, int64_t guard_frames) {
    double pos = sc_engine_position_at(e, sc_now_ns());
    int64_t allowed = (int64_t)floor(pos) - guard_frames + (int64_t)e->cap;
    int64_t n = allowed - atomic_load(&e->write_head);
    return n > 0 ? n : 0;
}

static void ring_write(SCEngine *e, const float *const *chans, uint32_t nch, uint32_t n) {
    const uint32_t ech = atomic_load_explicit(&e->nch, memory_order_relaxed);
    int64_t wh = atomic_load_explicit(&e->write_head, memory_order_relaxed);
    for (uint32_t c = 0; c < ech; c++) {
        float *dst = e->buf[c];
        const float *src = c < nch ? chans[c] : NULL;
        for (uint32_t i = 0; i < n; i++) dst[(uint32_t)((wh + i) & e->mask)] = src ? src[i] : 0.0f;
    }
    atomic_store_explicit(&e->write_head, wh + n, memory_order_release);
}

void sc_engine_write(SCEngine *e, const float *const *chans, uint32_t nch, uint32_t n) { ring_write(e, chans, nch, n); }
void sc_engine_set_end_frame(SCEngine *e, int64_t end_frame) { atomic_store(&e->end_frame, end_frame); }
int64_t sc_engine_end_frame(const SCEngine *e) { return atomic_load(&e->end_frame); }

void sc_engine_set_live(SCEngine *e, bool live, int64_t delay_ns) {
    atomic_store(&e->live_delay, delay_ns);
    atomic_store(&e->live, live);
}
void sc_engine_set_live_delay(SCEngine *e, int64_t delay_ns) { atomic_store(&e->live_delay, delay_ns); }
uint32_t sc_engine_live_overruns(const SCEngine *e) { return atomic_load(&e->live_overruns); }

static inline uint32_t abl_channels(const AudioBufferList *abl) {
    uint32_t n = 0;
    for (uint32_t b = 0; b < abl->mNumberBuffers; b++) n += abl->mBuffers[b].mNumberChannels;
    return n;
}
static inline uint32_t abl_frames(const AudioBufferList *abl) {
    if (abl->mNumberBuffers == 0) return 0;
    uint32_t nc = abl->mBuffers[0].mNumberChannels;
    if (nc == 0) return 0;
    return abl->mBuffers[0].mDataByteSize / (uint32_t)(sizeof(float) * nc);
}
static void abl_extract(const AudioBufferList *abl, uint32_t ch, float *dst, uint32_t n) {
    uint32_t base = 0;
    for (uint32_t b = 0; b < abl->mNumberBuffers; b++) {
        uint32_t nc = abl->mBuffers[b].mNumberChannels;
        if (ch < base + nc) {
            const float *src = (const float *)abl->mBuffers[b].mData;
            if (!src) break;
            uint32_t off = ch - base;
            for (uint32_t i = 0; i < n; i++) dst[i] = src[i * nc + off];
            return;
        }
        base += nc;
    }
    memset(dst, 0, n * sizeof(float));
}

static OSStatus tap_ioproc(AudioObjectID dev, const AudioTimeStamp *now, const AudioBufferList *in,
                           const AudioTimeStamp *in_time, AudioBufferList *out,
                           const AudioTimeStamp *out_time, void *client) {
    (void)dev; (void)now; (void)out; (void)out_time;
    SCEngine *e = client;
    if (!atomic_load_explicit(&e->live, memory_order_acquire)) return noErr;
    if (!in || !(in_time->mFlags & kAudioTimeStampHostTimeValid)) return noErr;
    uint32_t n = abl_frames(in);
    if (n == 0) return noErr;
    if (n > SC_MAX_FRAMES) { n = SC_MAX_FRAMES; atomic_fetch_add(&e->live_overruns, 1); }
    uint32_t ech = atomic_load_explicit(&e->nch, memory_order_relaxed);
    uint32_t nin = abl_channels(in);
    const float *ptrs[SC_MAX_CH];
    for (uint32_t c = 0; c < ech; c++) {
        abl_extract(in, c < nin ? c : nin - 1, e->tap[c], n);
        ptrs[c] = e->tap[c];
    }
    int64_t frame = atomic_load_explicit(&e->write_head, memory_order_relaxed);
    ring_write(e, ptrs, ech, n);
    int64_t t = sc_host_to_ns(in_time->mHostTime);
    if (wlock_try(e)) {
        anchor_store(e, frame, t + atomic_load_explicit(&e->live_delay, memory_order_relaxed));
        wlock_release(e);
    }
    return noErr;
}
AudioDeviceIOProc sc_tap_ioproc_ptr(void) { return tap_ioproc; }

// ============================================================================
// Output
// ============================================================================
struct SCOutput {
    SCEngine *e;
    double dev_rate;
    float *kernel; // (SC_PHASES + 1) * SC_TAPS

    _Atomic int64_t comp_ns;
    _Atomic float gain_target;
    _Atomic bool master;
    _Atomic bool sibling;
    _Atomic bool sib_fallback;
    uint32_t sib_slips;
    _Atomic double slew_s;        // steady-state loop time constant, seconds
    _Atomic double max_ppm;
    _Atomic double jump_ms;

    // clip scheduling
    _Atomic int64_t clip_start;
    _Atomic(const float *) clip_ptr;
    _Atomic uint32_t clip_len;
    _Atomic float clip_gain;

    // Tone control (bass/mid/treble). Not part of the timing: transforms the samples
    // after the timeline read, identically on every speaker. NULL = none.
    _Atomic(SCTone *) tone;
    _Atomic bool st_tone;

    // real-time state (IOProc thread only)
    float gain_cur;
    bool locked, was_playing, was_master_exact;
    uint32_t locked_epoch;
    double read_pos;
    double integ;        // PI controller integrator (rate correction, frames/frame)
    double lock_s;       // seconds since lock, for loop gear shifting
    double err_f;        // low-passed timing error (frames)
    float last[SC_MAX_CH];
    int recent_underrun;
    float X[SC_MAX_CH][SC_MAX_FRAMES];

    // stats
    _Atomic float st_err, st_drift, st_corr, st_pl, st_pr;
    _Atomic uint32_t st_resync, st_under, st_cb, st_fpc, st_devch;
    _Atomic int64_t st_last;
    _Atomic int32_t st_state, st_path, st_map;
};

static double bessel_i0(double x) {
    double sum = 1.0, term = 1.0, q = x * x / 4.0;
    for (int k = 1; k < 60; k++) {
        term *= q / ((double)k * (double)k);
        sum += term;
        if (term < 1e-15 * sum) break;
    }
    return sum;
}

// Kaiser-windowed sinc, 192 taps x 2048 phases (linearly interpolated), beta 13.5 (≈ −130 dB stopband). Cutoff at 0.97 of the lower Nyquist
// keeps the passband flat to ~20 kHz at 44.1 kHz while rejecting images/aliases.
static void build_kernel(SCOutput *o) {
    double src = atomic_load(&o->e->src_rate);
    double ratio = o->dev_rate / src;
    double fc = 0.97 * (ratio < 1.0 ? ratio : 1.0);
    const double beta = 13.5;
    const double half = SC_TAPS / 2.0;
    const double i0b = bessel_i0(beta);
    for (int j = 0; j <= SC_PHASES; j++) {
        double frac = (double)j / SC_PHASES;
        float *row = o->kernel + j * SC_TAPS;
        double h[SC_TAPS], sum = 0;
        for (int t = 0; t < SC_TAPS; t++) {
            double x = (double)(t - (SC_TAPS / 2 - 1)) - frac;
            double s = (fabs(x) < 1e-12) ? 1.0 : sin(M_PI * fc * x) / (M_PI * fc * x);
            double r = x / half;
            double w = (fabs(r) <= 1.0) ? bessel_i0(beta * sqrt(1.0 - r * r)) / i0b : 0.0;
            h[t] = fc * s * w;
            sum += h[t];
        }
        for (int t = 0; t < SC_TAPS; t++) row[t] = (float)(h[t] / sum); // unity DC gain
    }
}

SCOutput *sc_output_create(SCEngine *e, double device_rate) {
    SCOutput *o = calloc(1, sizeof(SCOutput));
    if (!o) return NULL;
    o->e = e;
    o->kernel = calloc((SC_PHASES + 1) * SC_TAPS, sizeof(float));
    atomic_store(&o->gain_target, 1.0f);
    o->gain_cur = 0.0f;
    atomic_store(&o->slew_s, 3.0);
    atomic_store(&o->max_ppm, 2000.0);
    atomic_store(&o->jump_ms, 8.0);
    atomic_store(&o->clip_start, INT64_MAX);
    sc_output_configure(o, device_rate);
    return o;
}

void sc_output_destroy(SCOutput *o) {
    if (!o) return;
    free(o->kernel);
    free(o);
}

void sc_output_configure(SCOutput *o, double device_rate) {
    o->dev_rate = device_rate > 0 ? device_rate : 48000.0;
    SCTone *t = atomic_load(&o->tone);
    if (t) sc_tone_set_rate(t, o->dev_rate); // stream is stopped here
    build_kernel(o);
    o->locked = false;
    o->was_playing = false;
    atomic_store(&o->sib_fallback, false);
}

void sc_output_set_compensation_ns(SCOutput *o, int64_t ns) { atomic_store(&o->comp_ns, ns); }
int64_t sc_output_compensation_ns(const SCOutput *o) { return atomic_load(&o->comp_ns); }
void sc_output_set_gain(SCOutput *o, float gain) { atomic_store(&o->gain_target, gain); }
void sc_output_set_master(SCOutput *o, bool m) { atomic_store(&o->master, m); }
void sc_output_set_clock_sibling(SCOutput *o, bool s) {
    if (s != atomic_load(&o->sibling)) atomic_store(&o->sib_fallback, false);
    atomic_store(&o->sibling, s);
}

void sc_output_set_controller(SCOutput *o, double slew_seconds, double max_ppm, double jump_ms) {
    atomic_store(&o->slew_s, slew_seconds < 0.05 ? 0.05 : slew_seconds);
    atomic_store(&o->max_ppm, max_ppm);
    atomic_store(&o->jump_ms, jump_ms);
}

void sc_output_schedule_clip(SCOutput *o, const float *samples, uint32_t len, int64_t start_ns, float gain) {
    atomic_store_explicit(&o->clip_start, INT64_MAX, memory_order_release);
    atomic_store(&o->clip_ptr, samples);
    atomic_store(&o->clip_len, samples ? len : 0);
    atomic_store(&o->clip_gain, gain);
    if (samples && len) atomic_store_explicit(&o->clip_start, start_ns, memory_order_release);
}

void sc_output_get_stats(const SCOutput *o, SCOutputStats *s) {
    s->error_ms = atomic_load(&o->st_err);
    s->drift_ppm = atomic_load(&o->st_drift);
    s->correction_ppm = atomic_load(&o->st_corr);
    s->peak_l = atomic_load(&o->st_pl);
    s->peak_r = atomic_load(&o->st_pr);
    s->resyncs = atomic_load(&o->st_resync);
    s->underruns = atomic_load(&o->st_under);
    s->callbacks = atomic_load(&o->st_cb);
    s->frames_per_callback = atomic_load(&o->st_fpc);
    s->device_channels = atomic_load(&o->st_devch);
    s->last_callback_ns = atomic_load(&o->st_last);
    s->state = atomic_load(&o->st_state);
    s->path = atomic_load(&o->st_path);
    s->mapping = atomic_load(&o->st_map);
    s->is_master = atomic_load(&o->master);
    s->clock_sibling = atomic_load(&o->sibling);
    s->sibling_fallback = atomic_load(&o->sib_fallback);
    s->tone_active = atomic_load(&o->st_tone);
}

void sc_output_set_tone(SCOutput *o, SCTone *t) {
    if (t) sc_tone_set_rate(t, o->dev_rate);
    atomic_store_explicit(&o->tone, t, memory_order_release);
}

typedef struct { int64_t lo, hi, wh, end, gate; bool fade; double ramp; uint32_t nch; } RingView;

static RingView ring_view(const SCEngine *e) {
    RingView v;
    v.wh = atomic_load_explicit(&e->write_head, memory_order_acquire);
    int64_t base = atomic_load_explicit(&e->base, memory_order_relaxed);
    v.end = atomic_load_explicit(&e->end_frame, memory_order_relaxed);
    v.gate = atomic_load_explicit(&e->gate_frame, memory_order_relaxed);
    v.fade = atomic_load_explicit(&e->gate_fade, memory_order_relaxed);
    v.ramp = 0.003 * atomic_load_explicit(&e->src_rate, memory_order_relaxed);
    v.nch = atomic_load_explicit(&e->nch, memory_order_relaxed);
    v.lo = v.wh - (int64_t)e->cap + 1;
    if (v.lo < base) v.lo = base;
    v.hi = v.wh < v.end ? v.wh : v.end;
    return v;
}

// Gate gain for a source position: silence before the start point; a 3 ms fade
// only when resuming/seeking mid-track (never at the start of a file).
static inline float gate_gain(const RingView *v, double p) {
    if (p < (double)v->gate) return 0.0f;
    if (!v->fade) return 1.0f;
    double g = (p - (double)v->gate) / v->ramp;
    return g >= 1.0 ? 1.0f : (float)g;
}

// Bit-perfect copy of integer frames [start, start+n). Returns true on underrun.
static bool copy_exact(SCOutput *o, int64_t start, uint32_t n) {
    SCEngine *e = o->e;
    RingView v = ring_view(e);
    bool under = false;
    for (uint32_t c = 0; c < v.nch; c++) {
        const float *b = e->buf[c];
        float *dst = o->X[c];
        for (uint32_t i = 0; i < n; i++) {
            int64_t f = start + (int64_t)i;
            if (f < v.lo || f >= v.hi) {
                if (c == 0 && f >= v.wh && f < v.end && f >= v.gate) under = true;
                dst[i] = 0.0f;
                continue;
            }
            float g = gate_gain(&v, (double)f);
            float s = b[(uint32_t)(f & e->mask)];
            dst[i] = g == 1.0f ? s : s * g;
        }
    }
    return under;
}

// Windowed-sinc fractional read of all channels. Returns true on underrun.
static bool resample(SCOutput *o, uint32_t n, double step) {
    SCEngine *e = o->e;
    RingView v = ring_view(e);
    const uint32_t mask = e->mask;
    bool under = false;
    float coef[SC_TAPS];

    for (uint32_t i = 0; i < n; i++) {
        double p = o->read_pos + step * (double)i;
        if (p < (double)v.gate - SC_TAPS || p >= (double)v.end + SC_TAPS) {
            for (uint32_t c = 0; c < v.nch; c++) o->X[c][i] = 0;
            continue;
        }
        double fl = floor(p);
        int64_t ip = (int64_t)fl;
        double ph = (p - fl) * SC_PHASES;
        int j = (int)ph;
        if (j >= SC_PHASES) j = SC_PHASES - 1;
        float a = (float)(ph - j);
        const float *k0 = o->kernel + j * SC_TAPS, *k1 = k0 + SC_TAPS;
        for (int t = 0; t < SC_TAPS; t++) coef[t] = k0[t] + (k1[t] - k0[t]) * a;

        int64_t start = ip - (SC_TAPS / 2 - 1);
        bool full = start >= v.lo && start + SC_TAPS <= v.hi;
        if (!full && start + SC_TAPS > v.wh && start + SC_TAPS <= v.end && p >= (double)v.gate) under = true;
        uint32_t idx = (uint32_t)(start & mask);
        bool contiguous = full && idx + SC_TAPS <= e->cap;
        float g = gate_gain(&v, p);
        for (uint32_t c = 0; c < v.nch; c++) {
            const float *b = e->buf[c];
            double acc = 0; // double accumulation: float rounding would add noise near −130 dB
            if (contiguous) {
                const float *pb = b + idx;
                for (int t = 0; t < SC_TAPS; t++) acc += (double)coef[t] * (double)pb[t];
            } else {
                for (int t = 0; t < SC_TAPS; t++) {
                    int64_t f = start + t;
                    if (f < v.lo || f >= v.hi) continue;
                    acc += (double)coef[t] * (double)b[(uint32_t)(f & mask)];
                }
            }
            o->X[c][i] = (float)(acc * g);
        }
    }
    return under;
}

// Map source channels to the device's channels without altering them, except
// where the device has fewer channels than the source.
static int32_t write_out(SCOutput *o, AudioBufferList *abl, uint32_t n, uint32_t nch) {
    const SCEngine *e = o->e;
    const uint32_t devch = abl_channels(abl);
    int32_t mapping;
    if (devch == 1) mapping = SC_MAP_MONO_DEVICE;
    else if (nch == 1) mapping = SC_MAP_DUAL_MONO;
    else if (devch >= nch) mapping = SC_MAP_DIRECT;
    else mapping = SC_MAP_DOWNMIX;

    uint32_t gc = 0;
    for (uint32_t b = 0; b < abl->mNumberBuffers; b++) {
        AudioBuffer *buf = &abl->mBuffers[b];
        float *dst = (float *)buf->mData;
        uint32_t nc = buf->mNumberChannels;
        if (!dst || nc == 0) { gc += nc; continue; }
        uint32_t capf = buf->mDataByteSize / (uint32_t)(sizeof(float) * nc);
        uint32_t m = n < capf ? n : capf;
        for (uint32_t c = 0; c < nc; c++, gc++) {
            switch (mapping) {
            case SC_MAP_DIRECT:
                if (gc < nch) for (uint32_t i = 0; i < m; i++) dst[i * nc + c] = o->X[gc][i];
                break;
            case SC_MAP_DUAL_MONO:
                if (gc < 2) for (uint32_t i = 0; i < m; i++) dst[i * nc + c] = o->X[0][i];
                break;
            case SC_MAP_DOWNMIX:
                if (gc < 2) {
                    const float *row = e->downmix[gc];
                    for (uint32_t i = 0; i < m; i++) {
                        float s = 0;
                        for (uint32_t k = 0; k < nch; k++) s += row[k] * o->X[k][i];
                        dst[i * nc + c] = s;
                    }
                }
                break;
            case SC_MAP_MONO_DEVICE: {
                for (uint32_t i = 0; i < m; i++) {
                    float s;
                    if (nch == 1) s = o->X[0][i];
                    else if (nch == 2) s = 0.5f * (o->X[0][i] + o->X[1][i]);
                    else {
                        float l = 0, r = 0;
                        for (uint32_t k = 0; k < nch; k++) { l += e->downmix[0][k] * o->X[k][i]; r += e->downmix[1][k] * o->X[k][i]; }
                        s = 0.5f * (l + r);
                    }
                    dst[i * nc + c] = s;
                }
                break;
            }
            }
        }
    }
    atomic_store_explicit(&o->st_devch, devch, memory_order_relaxed);
    return mapping;
}

static void zero_abl(AudioBufferList *abl) {
    for (uint32_t b = 0; b < abl->mNumberBuffers; b++)
        if (abl->mBuffers[b].mData) memset(abl->mBuffers[b].mData, 0, abl->mBuffers[b].mDataByteSize);
}

static void render(SCOutput *o, int64_t H, double rs, AudioBufferList *abl) {
    zero_abl(abl);
    uint32_t n = abl_frames(abl);
    if (n == 0) return;
    if (n > SC_MAX_FRAMES) n = SC_MAX_FRAMES;
    SCEngine *e = o->e;
    if (!(rs > 0.5 && rs < 2.0)) rs = 1.0;

    const double rate = atomic_load_explicit(&e->src_rate, memory_order_relaxed);
    const uint32_t nch = atomic_load_explicit(&e->nch, memory_order_relaxed);
    const double period_ns = 1e9 * rs / o->dev_rate;   // true duration of one device frame
    const int64_t comp = atomic_load_explicit(&o->comp_ns, memory_order_relaxed);
    const int64_t A = H + comp;                        // when this buffer's first frame is heard
    const bool playing = atomic_load_explicit(&e->playing, memory_order_acquire);
    const bool live = atomic_load_explicit(&e->live, memory_order_relaxed);
    const double step_true = rate * period_ns * 1e-9; // source frames per device frame
    // Bit-perfect clock master: same rate as the source, file playback.
    const bool is_master = atomic_load_explicit(&o->master, memory_order_relaxed);
    const bool is_sibling = !is_master && atomic_load_explicit(&o->sibling, memory_order_relaxed)
                            && !atomic_load_explicit(&o->sib_fallback, memory_order_relaxed);
    const bool exact = (is_master || is_sibling) && !live && fabs(o->dev_rate - rate) < 0.5;
    const uint32_t epoch = atomic_load_explicit(&e->epoch, memory_order_acquire);

    for (uint32_t c = 0; c < nch; c++) memset(o->X[c], 0, n * sizeof(float));

    int32_t state = SC_STATE_IDLE, path = SC_PATH_IDLE;
    float err_ms = 0, corr_ppm = 0;
    bool fade_out = false, declick = false, under = false;

    if (playing && exact) {
        // Original samples, unmodified. The master publishes "frame read_pos is heard
        // at A" for every follower; a clock sibling (same hardware clock) reads the
        // timeline and only checks that it really stays sample-locked.
        int64_t af, ah;
        anchor_read(e, &af, &ah);
        double desired = (double)af + (double)(A - ah) * 1e-9 * rate;
        if (!o->locked || o->locked_epoch != epoch || !o->was_master_exact) {
            declick = o->was_playing;
            o->read_pos = (double)llround(desired);
            o->locked = true;
            o->locked_epoch = epoch;
            o->err_f = desired - o->read_pos;
            o->sib_slips = 0;
        } else if (is_sibling) {
            double err = desired - o->read_pos;
            o->err_f += (err - o->err_f) / 32.0;
            err_ms = (float)(o->err_f / rate * 1000.0);
            if (fabs(o->err_f) > 1.5) {
                // More than 1.5 samples off: either the device's buffering changed
                // (re-align once) or the clocks are not actually locked (give up on
                // bit-perfect for this device and resample, to stay in sync).
                if (++o->sib_slips >= 2) {
                    atomic_store_explicit(&o->sib_fallback, true, memory_order_relaxed);
                    o->locked = false; // the resampler takes over from the next buffer
                } else {
                    declick = true;
                    atomic_fetch_add(&o->st_resync, 1);
                }
                o->read_pos = (double)llround(desired);
                o->err_f = desired - o->read_pos;
            }
        }
        int64_t start = (int64_t)o->read_pos;
        under = copy_exact(o, start, n);
        if (is_master && wlock_try(e)) {
            if (atomic_load_explicit(&e->epoch, memory_order_relaxed) == o->locked_epoch) anchor_store(e, start, A);
            wlock_release(e);
        }
        o->read_pos += (double)n;
        path = SC_PATH_BITPERFECT;
        state = SC_STATE_LOCKED;
    } else if (playing) {
        int64_t af, ah;
        anchor_read(e, &af, &ah);
        double desired = (double)af + (double)(A - ah) * 1e-9 * rate;
        double step = step_true;
        if (!o->locked) {
            o->read_pos = desired;
            o->locked = true;
            o->integ = 0;
            o->lock_s = 0;
            o->err_f = 0;
            declick = o->was_playing;
        } else {
            double err = desired - o->read_pos;
            err_ms = (float)(err / rate * 1000.0);
            double jump = atomic_load_explicit(&o->jump_ms, memory_order_relaxed) * rate / 1000.0;
            if (fabs(err) > jump) {
                o->read_pos = desired; // re-lock: buffering on the device changed
                o->integ = 0;
                o->lock_s = 0;
                o->err_f = 0;
                declick = true;
                atomic_fetch_add(&o->st_resync, 1);
            } else {
                // Type-2 loop (PI) on a low-passed error, with gear shifting.
                // The HAL rate scalar does most of the work (feed-forward); the
                // integrator learns what it gets wrong. The error measurement carries
                // white noise from host-time quantization (41.7 ns ticks); any of it
                // reaching the resampling ratio becomes phase modulation (jitter), so
                // in steady state the loop is slow and the error is low-passed.
                // Right after locking, a fast gear absorbs the initial rate error.
                double cb_s = (double)n / o->dev_rate; // callback period (device clock)
                double tp_s = atomic_load_explicit(&o->slew_s, memory_order_relaxed);
                double fast_s = 0.25 < tp_s ? 0.25 : tp_s;
                double t = o->lock_s;
                if (t < 6 * fast_s) tp_s = fast_s;
                else if (t < 6 * fast_s + 2 * tp_s) {
                    double f = (t - 6 * fast_s) / (2 * tp_s);
                    tp_s = fast_s * pow(tp_s / fast_s, f); // geometric glide
                }
                o->lock_s = t + cb_s;
                double tp = tp_s / cb_s;               // in callbacks
                double tf = tp / 4 < 1 ? 1 : tp / 4;   // error filter
                o->err_f += (err - o->err_f) / tf;
                err = o->err_f;
                double kp = 1.0 / ((double)n * tp);
                double ki = kp / (4.0 * tp);
                double maxc = step_true * atomic_load_explicit(&o->max_ppm, memory_order_relaxed) * 1e-6;
                o->integ += ki * err;
                if (o->integ > maxc) o->integ = maxc;
                if (o->integ < -maxc) o->integ = -maxc;
                double corr = kp * err + o->integ;
                if (corr > maxc) corr = maxc;
                if (corr < -maxc) corr = -maxc;
                step = step_true + corr;
                corr_ppm = (float)(corr / step_true * 1e6);
            }
        }
        under = resample(o, n, step);
        o->read_pos += step * (double)n;
        path = SC_PATH_RESAMPLED;
        state = fabsf(err_ms) < 0.25f ? SC_STATE_LOCKED : SC_STATE_CONVERGING;
    } else if (o->was_playing && o->locked) {
        // one last buffer so we can fade out instead of clicking
        if (o->was_master_exact) copy_exact(o, (int64_t)o->read_pos, n);
        else resample(o, n, step_true);
        fade_out = true;
    }
    if (under && playing) {
        atomic_fetch_add(&o->st_under, 1);
        o->recent_underrun = 50;
    }
    if (o->recent_underrun > 0) {
        o->recent_underrun--;
        if (playing) state = SC_STATE_UNDERRUN;
    }
    if (!playing) o->locked = false;
    o->was_playing = playing;
    o->was_master_exact = playing && exact;

    if (fade_out) {
        uint32_t len = (uint32_t)(0.008 * o->dev_rate);
        if (len > n) len = n;
        for (uint32_t c = 0; c < nch; c++)
            for (uint32_t i = 0; i < n; i++) o->X[c][i] *= i < len ? 1.0f - (float)i / (float)len : 0.0f;
    }

    // Volume. At unity (the default) samples pass untouched.
    const float gt = atomic_load_explicit(&o->gain_target, memory_order_relaxed);
    float gc = o->gain_cur;
    if (gc == gt && gt == 1.0f) {
        // bit-transparent
    } else if (gc == gt) {
        for (uint32_t c = 0; c < nch; c++) for (uint32_t i = 0; i < n; i++) o->X[c][i] *= gt;
    } else {
        const float k = 0.0015f;
        float g0 = gc;
        for (uint32_t c = 0; c < nch; c++) {
            gc = g0;
            for (uint32_t i = 0; i < n; i++) { gc += (gt - gc) * k; o->X[c][i] *= gc; }
        }
        if (fabsf(gt - gc) < 1e-4f) gc = gt; // float smoothing stalls just short of target
    }
    o->gain_cur = gc;

    if (declick) {
        // Remove the step discontinuity of a jump with a short decaying offset.
        uint32_t len = n < 96 ? n : 96;
        for (uint32_t c = 0; c < nch; c++) {
            float d = o->last[c] - o->X[c][0];
            for (uint32_t i = 0; i < len; i++) o->X[c][i] += d * (1.0f - (float)i / (float)len);
        }
    }

    // Tone control on the program audio (not on test tones or calibration probes).
    SCTone *tone = atomic_load_explicit(&o->tone, memory_order_acquire);
    float *xs[SC_MAX_CH];
    for (uint32_t c = 0; c < nch; c++) xs[c] = o->X[c];
    atomic_store_explicit(&o->st_tone, tone && sc_tone_process(tone, xs, nch, n), memory_order_relaxed);

    // Scheduled clip (test tone / calibration probe), timed by the same clock math.
    int64_t cs = atomic_load_explicit(&o->clip_start, memory_order_acquire);
    if (cs != INT64_MAX) {
        const float *cp = atomic_load(&o->clip_ptr);
        uint32_t cl = atomic_load(&o->clip_len);
        float cg = atomic_load(&o->clip_gain);
        int64_t cs2 = atomic_load_explicit(&o->clip_start, memory_order_acquire);
        if (cp && cs == cs2) {
            double idx0 = (double)(A - cs) / period_ns;
            if (idx0 + n >= 0 && idx0 < (double)cl) {
                uint32_t targets = nch >= 2 ? 2 : 1;
                for (uint32_t i = 0; i < n; i++) {
                    long long idx = llround(idx0 + (double)i);
                    if (idx < 0 || idx >= (long long)cl) continue;
                    for (uint32_t c = 0; c < targets; c++) o->X[c][i] += cp[idx] * cg;
                }
            }
        }
    }

    float pl = 0, pr = 0;
    uint32_t rch = nch >= 2 ? 1 : 0;
    for (uint32_t i = 0; i < n; i++) {
        float a = fabsf(o->X[0][i]), b = fabsf(o->X[rch][i]);
        if (a > pl) pl = a;
        if (b > pr) pr = b;
    }
    for (uint32_t c = 0; c < nch; c++) o->last[c] = o->X[c][n - 1];
    int32_t mapping = write_out(o, abl, n, nch);

    atomic_store_explicit(&o->st_err, err_ms, memory_order_relaxed);
    atomic_store_explicit(&o->st_drift, (float)((1.0 / rs - 1.0) * 1e6), memory_order_relaxed);
    atomic_store_explicit(&o->st_corr, corr_ppm, memory_order_relaxed);
    atomic_store_explicit(&o->st_pl, pl, memory_order_relaxed);
    atomic_store_explicit(&o->st_pr, pr, memory_order_relaxed);
    atomic_store_explicit(&o->st_fpc, n, memory_order_relaxed);
    atomic_store_explicit(&o->st_last, H, memory_order_relaxed);
    atomic_store_explicit(&o->st_state, state, memory_order_relaxed);
    atomic_store_explicit(&o->st_map, mapping, memory_order_relaxed);
    if (path != SC_PATH_IDLE) atomic_store_explicit(&o->st_path, path, memory_order_relaxed);
    atomic_fetch_add_explicit(&o->st_cb, 1, memory_order_relaxed);
}

static OSStatus output_ioproc(AudioObjectID dev, const AudioTimeStamp *now, const AudioBufferList *in,
                              const AudioTimeStamp *in_time, AudioBufferList *out,
                              const AudioTimeStamp *out_time, void *client) {
    (void)dev; (void)now; (void)in; (void)in_time;
    SCOutput *o = client;
    if (!out) return noErr;
    if (!(out_time->mFlags & kAudioTimeStampHostTimeValid)) { zero_abl(out); return noErr; }
    double rs = (out_time->mFlags & kAudioTimeStampRateScalarValid) ? out_time->mRateScalar : 1.0;
    render(o, sc_host_to_ns(out_time->mHostTime), rs, out);
    return noErr;
}
AudioDeviceIOProc sc_output_ioproc_ptr(void) { return output_ioproc; }

OSStatus sc_output_render(SCOutput *o, uint64_t out_host_time, double rate_scalar, AudioBufferList *out_data) {
    render(o, sc_host_to_ns(out_host_time), rate_scalar, out_data);
    return noErr;
}

// ============================================================================
// Capture
// ============================================================================
struct SCCapture {
    float *buf;
    uint32_t cap;
    _Atomic uint32_t len;
    _Atomic int64_t first_ns;
    _Atomic bool armed;
    _Atomic uint32_t glitches;
    int64_t expect_ns;
    double rate;
    // Host time of every input block. Mapping a sample to time through these follows the
    // microphone's real clock and survives dropped input; first_ns + k/rate drifts by
    // ~1.5 ms over 30 s at 50 ppm.
    uint32_t *blk_idx;
    int64_t *blk_ns;
    uint32_t blk_cap;
    _Atomic uint32_t nblk;
};

SCCapture *sc_capture_create(uint32_t capacity_frames, double rate) {
    SCCapture *c = calloc(1, sizeof(SCCapture));
    if (!c) return NULL;
    c->cap = capacity_frames;
    c->rate = rate > 0 ? rate : 48000.0;
    c->buf = calloc(capacity_frames, sizeof(float));
    c->blk_cap = capacity_frames / 16 + 16;
    c->blk_idx = calloc(c->blk_cap, sizeof(uint32_t));
    c->blk_ns = calloc(c->blk_cap, sizeof(int64_t));
    if (!c->buf || !c->blk_idx || !c->blk_ns) { sc_capture_destroy(c); return NULL; }
    return c;
}
void sc_capture_destroy(SCCapture *c) {
    if (!c) return;
    free(c->buf);
    free(c->blk_idx);
    free(c->blk_ns);
    free(c);
}
void sc_capture_arm(SCCapture *c) {
    atomic_store(&c->armed, false);
    atomic_store(&c->len, 0);
    atomic_store(&c->first_ns, 0);
    atomic_store(&c->glitches, 0);
    atomic_store(&c->nblk, 0);
    c->expect_ns = 0;
    atomic_store_explicit(&c->armed, true, memory_order_release);
}
void sc_capture_disarm(SCCapture *c) { atomic_store(&c->armed, false); }
uint32_t sc_capture_length(const SCCapture *c) { return atomic_load_explicit(&c->len, memory_order_acquire); }
const float *sc_capture_data(const SCCapture *c) { return c->buf; }
int64_t sc_capture_first_ns(const SCCapture *c) { return atomic_load(&c->first_ns); }
uint32_t sc_capture_glitches(const SCCapture *c) { return atomic_load(&c->glitches); }

double sc_capture_time_ns(const SCCapture *c, double index) {
    uint32_t nb = atomic_load_explicit(&c->nblk, memory_order_acquire);
    if (nb == 0) return (double)atomic_load(&c->first_ns) + index * 1e9 / c->rate;
    // last block starting at or before index
    uint32_t lo = 0, hi = nb - 1;
    while (lo < hi) {
        uint32_t mid = (lo + hi + 1) / 2;
        if ((double)c->blk_idx[mid] <= index) lo = mid; else hi = mid - 1;
    }
    // Local rate from neighbouring blocks (true mic clock), nominal if there is one block.
    double ns_per = 1e9 / c->rate;
    uint32_t a = lo > 4 ? lo - 4 : 0, b = lo + 4 < nb ? lo + 4 : nb - 1;
    if (b > a && c->blk_idx[b] > c->blk_idx[a]) {
        double est = (double)(c->blk_ns[b] - c->blk_ns[a]) / (double)(c->blk_idx[b] - c->blk_idx[a]);
        if (fabs(est / ns_per - 1.0) < 0.01) ns_per = est; // ignore spans with a dropout
    }
    return (double)c->blk_ns[lo] + (index - (double)c->blk_idx[lo]) * ns_per;
}

static OSStatus capture_ioproc(AudioObjectID dev, const AudioTimeStamp *now, const AudioBufferList *in,
                               const AudioTimeStamp *in_time, AudioBufferList *out,
                               const AudioTimeStamp *out_time, void *client) {
    (void)dev; (void)now; (void)out; (void)out_time;
    SCCapture *c = client;
    if (!atomic_load_explicit(&c->armed, memory_order_acquire) || !in) return noErr;
    if (!(in_time->mFlags & kAudioTimeStampHostTimeValid)) return noErr;
    uint32_t n = abl_frames(in);
    if (n == 0 || in->mNumberBuffers == 0) return noErr;
    int64_t t = sc_host_to_ns(in_time->mHostTime);
    uint32_t len = atomic_load_explicit(&c->len, memory_order_relaxed);
    if (len == 0) atomic_store(&c->first_ns, t);
    else if (c->expect_ns && llabs(t - c->expect_ns) > 2000000) atomic_fetch_add(&c->glitches, 1);
    double rs = (in_time->mFlags & kAudioTimeStampRateScalarValid) ? in_time->mRateScalar : 1.0;
    const AudioBuffer *b = &in->mBuffers[0];
    const float *src = b->mData;
    uint32_t nc = b->mNumberChannels;
    if (!src || nc == 0) return noErr;
    uint32_t room = c->cap - len;
    uint32_t m = n < room ? n : room;
    for (uint32_t i = 0; i < m; i++) c->buf[len + i] = src[i * nc];
    uint32_t nb = atomic_load_explicit(&c->nblk, memory_order_relaxed);
    if (m > 0 && nb < c->blk_cap) {
        c->blk_idx[nb] = len;
        c->blk_ns[nb] = t;
        atomic_store_explicit(&c->nblk, nb + 1, memory_order_release);
    }
    atomic_store_explicit(&c->len, len + m, memory_order_release);
    // A gap in input timestamps means the HAL dropped input: flag it, calibration will retry.
    c->expect_ns = t + (int64_t)((double)n * 1e9 * rs / c->rate);
    return noErr;
}
AudioDeviceIOProc sc_capture_ioproc_ptr(void) { return capture_ioproc; }
