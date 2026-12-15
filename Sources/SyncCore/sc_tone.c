// Three-band tone control. See include/sc_tone.h.
#include "sc_tone.h"
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define TONE_CH 8
#define TONE_SUB 32            // frames per coefficient update while gains glide
#define TONE_TAU_S 0.030       // parameter smoothing time constant

static const double kFreq[3] = { 120.0, 1000.0, 6000.0 };
static const double kQ[3] = { 0.707, 0.7, 0.707 };
enum { LOWSHELF, PEAK, HIGHSHELF };

struct SCToneParams {
    _Atomic float g[3];
    _Atomic bool enabled;
    _Atomic bool headroom;
};

typedef struct { double b0, b1, b2, a1, a2; } BQ;
typedef struct { double z1, z2; } ST;

#define TONE_SUM_MAX_DB 18.0f  // general + speaker gains, combined

struct SCTone {
    const SCToneParams *p;                 // general (all speakers)
    _Atomic(const SCToneParams *) local;   // this speaker's own, added per band (may be NULL)
    double rate;
    double alpha;          // smoothing step per TONE_SUB frames
    double alpha_fast;     // headroom attack (2 ms): level drops before a boost can clip
    double cur[3];         // smoothed gains (dB)
    double cur_head;       // smoothed headroom gain (dB)
    float last_tgt[3];
    bool last_head_on;
    double tgt_head;
    bool designed;
    bool active;           // filters ran in the previous block
    BQ bq[3];
    ST st[TONE_CH][3];
};

static void design(BQ *q, int type, double rate, double f0, double Q, double db) {
    const double A = pow(10.0, db / 40.0);
    if (f0 > 0.45 * rate) f0 = 0.45 * rate;
    const double w0 = 2.0 * M_PI * f0 / rate, cs = cos(w0), sn = sin(w0);
    const double al = sn / (2.0 * Q);
    double b0, b1, b2, a0, a1, a2;
    if (type == PEAK) {
        b0 = 1 + al * A; b1 = -2 * cs; b2 = 1 - al * A;
        a0 = 1 + al / A; a1 = -2 * cs; a2 = 1 - al / A;
    } else {
        const double s = 2.0 * sqrt(A) * al;
        if (type == LOWSHELF) {
            b0 = A * ((A + 1) - (A - 1) * cs + s); b1 = 2 * A * ((A - 1) - (A + 1) * cs); b2 = A * ((A + 1) - (A - 1) * cs - s);
            a0 = (A + 1) + (A - 1) * cs + s;      a1 = -2 * ((A - 1) + (A + 1) * cs);    a2 = (A + 1) + (A - 1) * cs - s;
        } else {
            b0 = A * ((A + 1) + (A - 1) * cs + s); b1 = -2 * A * ((A - 1) + (A + 1) * cs); b2 = A * ((A + 1) + (A - 1) * cs - s);
            a0 = (A + 1) - (A - 1) * cs + s;      a1 = 2 * ((A - 1) - (A + 1) * cs);      a2 = (A + 1) - (A - 1) * cs - s;
        }
    }
    q->b0 = b0 / a0; q->b1 = b1 / a0; q->b2 = b2 / a0; q->a1 = a1 / a0; q->a2 = a2 / a0;
}

static double bq_mag2(const BQ *q, double w) {
    // |H(e^jw)|^2
    const double c1 = cos(w), s1 = sin(w), c2 = cos(2 * w), s2 = sin(2 * w);
    const double nr = q->b0 + q->b1 * c1 + q->b2 * c2, ni = -(q->b1 * s1 + q->b2 * s2);
    const double dr = 1.0 + q->a1 * c1 + q->a2 * c2, di = -(q->a1 * s1 + q->a2 * s2);
    return (nr * nr + ni * ni) / (dr * dr + di * di);
}

static double peak_boost_db(double rate, const double g[3]) {
    if (g[0] <= 0 && g[1] <= 0 && g[2] <= 0) return 0;
    BQ q[3];
    for (int k = 0; k < 3; k++) design(&q[k], k, rate, kFreq[k], kQ[k], g[k]);
    double top = 20000.0 < 0.49 * rate ? 20000.0 : 0.49 * rate, peak = 0;
    for (int i = 0; i <= 120; i++) {
        double hz = 20.0 * pow(top / 20.0, i / 120.0);
        double w = 2 * M_PI * hz / rate, m2 = 1;
        for (int k = 0; k < 3; k++) m2 *= bq_mag2(&q[k], w);
        double db = 10 * log10(m2);
        if (db > peak) peak = db;
    }
    return peak;
}

double sc_tone_headroom_db(double rate, float b, float m, float t) {
    const double g[3] = { b, m, t };
    return -peak_boost_db(rate, g);
}

double sc_tone_response_db(double rate, float b, float m, float t, bool headroom, double hz) {
    const double g[3] = { b, m, t };
    double db = headroom ? -peak_boost_db(rate, g) : 0;
    for (int k = 0; k < 3; k++) {
        BQ q; design(&q, k, rate, kFreq[k], kQ[k], g[k]);
        db += 10 * log10(bq_mag2(&q, 2 * M_PI * hz / rate));
    }
    return db;
}

SCToneParams *sc_tone_params_create(void) { return calloc(1, sizeof(SCToneParams)); }
void sc_tone_params_destroy(SCToneParams *p) { free(p); }

static float clampdb(float v) { return v > SC_TONE_MAX_DB ? SC_TONE_MAX_DB : v < -SC_TONE_MAX_DB ? -SC_TONE_MAX_DB : (v == v ? v : 0); }

void sc_tone_params_set(SCToneParams *p, bool enabled, float b, float m, float t, bool headroom) {
    atomic_store(&p->g[0], clampdb(b));
    atomic_store(&p->g[1], clampdb(m));
    atomic_store(&p->g[2], clampdb(t));
    atomic_store(&p->headroom, headroom);
    atomic_store_explicit(&p->enabled, enabled, memory_order_release);
}

SCTone *sc_tone_create(const SCToneParams *p, double rate) {
    SCTone *t = calloc(1, sizeof(SCTone));
    if (!t) return NULL;
    t->p = p;
    sc_tone_set_rate(t, rate);
    return t;
}
void sc_tone_destroy(SCTone *t) { free(t); }

void sc_tone_set_local(SCTone *t, const SCToneParams *local) { atomic_store_explicit(&t->local, local, memory_order_release); }

void sc_tone_reset(SCTone *t) {
    memset(t->st, 0, sizeof t->st);
    memset(t->cur, 0, sizeof t->cur);
    t->cur_head = 0;
    t->tgt_head = 0;
    t->last_tgt[0] = t->last_tgt[1] = t->last_tgt[2] = 0;
    t->last_head_on = false;
    t->designed = false;
    t->active = false;
}

void sc_tone_set_rate(SCTone *t, double rate) {
    t->rate = rate > 0 ? rate : 48000.0;
    t->alpha = 1.0 - exp(-(double)TONE_SUB / (TONE_TAU_S * t->rate));
    t->alpha_fast = 1.0 - exp(-(double)TONE_SUB / (0.002 * t->rate));
    sc_tone_reset(t);
}

static double glide(double cur, double tgt, double a) {
    double d = tgt - cur;
    if (fabs(d) < 1e-4) return tgt;
    return cur + d * a;
}

bool sc_tone_process(SCTone *t, float *const *ch, uint32_t nch, uint32_t n) {
    const bool on = atomic_load_explicit(&t->p->enabled, memory_order_acquire);
    const SCToneParams *lp = atomic_load_explicit(&t->local, memory_order_acquire);
    const bool lon = lp && atomic_load_explicit(&lp->enabled, memory_order_acquire);
    float tg[3];
    for (int k = 0; k < 3; k++) {
        float g = (on ? atomic_load_explicit(&t->p->g[k], memory_order_relaxed) : 0.0f)
                + (lon ? atomic_load_explicit(&lp->g[k], memory_order_relaxed) : 0.0f);
        tg[k] = g > TONE_SUM_MAX_DB ? TONE_SUM_MAX_DB : g < -TONE_SUM_MAX_DB ? -TONE_SUM_MAX_DB : g;
    }
    // Clipping protection follows the general setting, whichever layer is boosting.
    const bool head_on = (on || lon) && atomic_load_explicit(&t->p->headroom, memory_order_relaxed);
    // Headroom target: recomputed only when the targets change (not per block).
    if (tg[0] != t->last_tgt[0] || tg[1] != t->last_tgt[1] || tg[2] != t->last_tgt[2] || head_on != t->last_head_on) {
        const double g[3] = { tg[0], tg[1], tg[2] };
        t->tgt_head = head_on ? -peak_boost_db(t->rate, g) : 0;
        memcpy(t->last_tgt, tg, sizeof tg);
        t->last_head_on = head_on;
    }
    const bool flat_target = tg[0] == 0 && tg[1] == 0 && tg[2] == 0 && t->tgt_head == 0;
    const bool settled_flat = t->cur[0] == 0 && t->cur[1] == 0 && t->cur[2] == 0 && t->cur_head == 0;
    if (flat_target && settled_flat) {
        if (t->active) { memset(t->st, 0, sizeof t->st); t->active = false; t->designed = false; }
        return false; // bypass: samples untouched
    }
    if (nch > TONE_CH) nch = TONE_CH;
    t->active = true;
    for (uint32_t off = 0; off < n; off += TONE_SUB) {
        const uint32_t len = n - off < TONE_SUB ? n - off : TONE_SUB;
        bool changed = !t->designed;
        for (int k = 0; k < 3; k++) {
            double c = glide(t->cur[k], tg[k], t->alpha);
            if (c != t->cur[k]) { t->cur[k] = c; changed = true; }
        }
        const double h0 = t->cur_head;
        t->cur_head = glide(t->cur_head, t->tgt_head, t->tgt_head < t->cur_head ? t->alpha_fast : t->alpha);
        if (changed) {
            for (int k = 0; k < 3; k++) design(&t->bq[k], k, t->rate, kFreq[k], kQ[k], t->cur[k]);
            t->designed = true;
        }
        // Headroom gain ramps linearly across the sub-block (no zipper noise).
        const double g0 = pow(10.0, h0 / 20.0), g1 = pow(10.0, t->cur_head / 20.0);
        const double dg = (g1 - g0) / (double)len;
        for (uint32_t c = 0; c < nch; c++) {
            float *x = ch[c] + off;
            ST s[3];
            memcpy(s, t->st[c], sizeof s);
            double g = g0;
            for (uint32_t i = 0; i < len; i++) {
                g += dg;
                double v = (double)x[i] * g;
                for (int k = 0; k < 3; k++) {
                    const BQ *q = &t->bq[k];
                    const double y = q->b0 * v + s[k].z1;
                    s[k].z1 = q->b1 * v - q->a1 * y + s[k].z2;
                    s[k].z2 = q->b2 * v - q->a2 * y;
                    v = y;
                }
                x[i] = (float)v;
            }
            memcpy(t->st[c], s, sizeof s);
        }
    }
    return true;
}
