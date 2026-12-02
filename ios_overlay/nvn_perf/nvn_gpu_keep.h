// GPU clock keeper (pure state machine, shared by Mac / iOS; upstream e227582 + iOS Mode 2 anti-downclock boost).
// Apple Silicon (macOS & iOS) sets the GPU clock from recent GPU busy fraction.
// 1. Reactive mode (DM_GPU_KEEP=on, default): when frames are held longer than the shortest hold seen (e.g. 30 fps vs 60 fps)
//    and GPU time is > 60% of the shortest period, keeps the GPU busy with tiny 32-thread idle-gap compute spins for up to 4 s
//    so the GPU clock rises out of the 30-fps DVFS trap and 60 fps recovers cleanly. Zero overhead at 60 fps.
// 2. Boost mode (DM_GPU_KEEP=boost, opt-in): also runs brief (<= 1.5 s) anti-downclock nudges at 60 fps ONLY when thermal
//    state is Nominal (0), Low Power Mode is off, and recent GPU time rose above 72% of 16.67 ms (12.0 ms — indicating iOS DVFS
//    halved the GPU clock, e.g. A20 Pro 6.5 ms -> 13.1 ms). Stops immediately once GPU drops <= 62% (10.3 ms) or backs off
//    exponentially (10 s -> 20 s -> 40 s -> 60 s) if the GPU is already at peak clock.
#pragma once
#include <stdint.h>

#define GPU_KEEP_LONGER 1.5                 // a present period above this many times the shortest one seen is a longer hold (2 vsyncs against 1, 3 against 2)
#define GPU_KEEP_SCRIPTED 2.5               // and at this many times or more, a hold the game chose: not probed (3 vsyncs against 1)
#define GPU_KEEP_SETTLE 30                  // presents in a row at one period before it can be the shortest hold (half a second at 60 fps)
#define GPU_KEEP_HOLD_NS 4000000000ull      // time (with >= GPU_KEEP_SETTLE presents) a shorter hold must last before clearing losses / DONE (longer than nvn_fstep's 3 s FSTEP_PROBE_MAX)
#define GPU_KEEP_FIT 0.6                    // a frame's GPU time above this share of the shortest period: the GPU's clock may be what keeps the longer hold
#define GPU_KEEP_PROBE_NS 4000000000ull     // clock rise window for reactive 30-fps recovery
#define GPU_KEEP_COOL_NS 8000000000ull      // the wait after the first loss, doubled after each further one
#define GPU_KEEP_TRIES 4                    // losses in a row before waiting for the hold to shorten and stay short

// Proactive 60-fps anti-downclock boost thresholds (only active when boost_en != 0 and thermalState == Nominal)
#define GPU_KEEP_BOOST_HI 0.72              // 12.0 ms at 60 fps: DVFS downclock detected
#define GPU_KEEP_BOOST_LO 0.62              // 10.3 ms at 60 fps: GPU clock lifted back up (win)
#define GPU_KEEP_BOOST_NS 1500000000ull     // max 1.5 s per proactive nudge burst
#define GPU_KEEP_BOOST_COOL_NS 10000000000ull
#define GPU_KEEP_BOOST_COOL_MAX 60000000000ull

enum { GPU_KEEP_IDLE, GPU_KEEP_PROBE, GPU_KEEP_COOL, GPU_KEEP_DONE };
enum { GPU_KEEP_EV_NONE, GPU_KEEP_EV_START, GPU_KEEP_EV_WON, GPU_KEEP_EV_LOST, GPU_KEEP_EV_STOPPED, GPU_KEEP_EV_SCRIPTED };

typedef struct {
    double p_min;       // the shortest present period kept for GPU_KEEP_SETTLE presents in a row, in seconds (0: none yet)
    double period;      // the latest present's period, in seconds
    double run;         // the period of the current run of presents at one period, and its length
    uint32_t run_n;
    uint64_t t_short;   // when the current run of non-longer presents started (ns; valid while short_n > 0)
    uint32_t short_n;   // consecutive non-longer presents since the last longer hold
    int state;          // GPU_KEEP_* (Mode 1: reactive 30-fps recovery)
    int losses;         // probes lost in a row since the last sustained stay at the shortest hold
    uint64_t t_state;   // when state was entered (the caller's clock, ns)
    uint64_t cool_ns;   // the current wait in GPU_KEEP_COOL
    uint32_t probes, won, lost;
    // Mode 2 (proactive 60-fps anti-downclock boost, strictly gated on Nominal thermal state)
    int boost_en;       // 1 = DM_GPU_KEEP=boost enabled
    int bstate;         // GPU_KEEP_IDLE / GPU_KEEP_PROBE / GPU_KEEP_COOL
    uint64_t bt_state;  // when bstate was entered (ns)
    uint64_t bcool_ns;  // current backoff in GPU_KEEP_COOL (10 s -> 60 s)
    uint64_t bt_low;    // start time of sustained low GPU time (<= BOOST_LO) to clear backoff
    uint32_t bprobes, bwon, blost;
} nvn_gpu_keep;

static inline int nvn_gpu_keep_longer(const nvn_gpu_keep *k) { return k->p_min > 0 && k->period > k->p_min * GPU_KEEP_LONGER; }
static inline int nvn_gpu_keep_scripted(const nvn_gpu_keep *k) { return k->p_min > 0 && k->period >= k->p_min * GPU_KEEP_SCRIPTED; }
static inline int nvn_gpu_keep_spin(const nvn_gpu_keep *k) { return k->state == GPU_KEEP_PROBE; }
static inline int nvn_gpu_keep_boost_spin(const nvn_gpu_keep *k) { return k->boost_en && !nvn_gpu_keep_longer(k) && k->bstate == GPU_KEEP_PROBE; }

static inline void nvn_gpu_keep_try_clear(nvn_gpu_keep *k, uint64_t now) {
    if (k->short_n >= GPU_KEEP_SETTLE && now >= k->t_short && now - k->t_short >= GPU_KEEP_HOLD_NS) {
        k->losses = 0; k->cool_ns = 0;
        if (k->state == GPU_KEEP_COOL || k->state == GPU_KEEP_DONE) k->state = GPU_KEEP_IDLE;
    }
}

// Each present's period (the minimum time it is shown; 0 = unlimited, not a hold) and the caller's clock (ns).
static inline void nvn_gpu_keep_period(nvn_gpu_keep *k, double period, uint64_t now) {
    if (!(period > 0)) return;
    k->period = period;
    if (k->run > 0 && period > k->run * 0.99 && period < k->run * 1.01) { if (k->run_n < UINT32_MAX) k->run_n++; }
    else { k->run = period; k->run_n = 1; }
    if (k->run_n >= GPU_KEEP_SETTLE && (!(k->p_min > 0) || k->run < k->p_min * 0.99)) k->p_min = k->run;
    if (nvn_gpu_keep_longer(k)) { k->short_n = 0; }
    else if (k->p_min > 0) {
        if (!k->short_n) k->t_short = now;
        if (k->short_n < UINT32_MAX) k->short_n++;
        nvn_gpu_keep_try_clear(k, now);
    }
}

// Mode 1 step: reactive recovery when frames are held longer (30 fps against 60 fps).
static inline int nvn_gpu_keep_step(nvn_gpu_keep *k, uint64_t now, double gpu_ms, int allowed) {
    if (!nvn_gpu_keep_longer(k)) {   // back at the shortest hold: stop an active probe at once (won); back-off clears only once the shorter hold lasts GPU_KEEP_HOLD_NS
        int ev = k->state == GPU_KEEP_PROBE ? GPU_KEEP_EV_WON : GPU_KEEP_EV_NONE;
        if (ev) { k->won++; k->state = GPU_KEEP_IDLE; }
        nvn_gpu_keep_try_clear(k, now);
        return ev;
    }
    switch (k->state) {
    case GPU_KEEP_IDLE:
        if (allowed && !nvn_gpu_keep_scripted(k) && gpu_ms > GPU_KEEP_FIT * k->p_min * 1e3) { k->state = GPU_KEEP_PROBE; k->t_state = now; k->probes++; return GPU_KEEP_EV_START; }
        return GPU_KEEP_EV_NONE;
    case GPU_KEEP_PROBE:
        if (!allowed) { k->state = GPU_KEEP_IDLE; return GPU_KEEP_EV_STOPPED; }   // not a loss: the probe did not get its time
        if (nvn_gpu_keep_scripted(k)) { k->state = GPU_KEEP_IDLE; return GPU_KEEP_EV_SCRIPTED; }   // the game chose a much longer hold meanwhile: neither won nor lost
        if (now < k->t_state || now - k->t_state < GPU_KEEP_PROBE_NS) return GPU_KEEP_EV_NONE;
        k->lost++; k->losses++; k->t_state = now;
        k->cool_ns = k->cool_ns ? k->cool_ns * 2 : GPU_KEEP_COOL_NS;
        k->state = k->losses >= GPU_KEEP_TRIES ? GPU_KEEP_DONE : GPU_KEEP_COOL;
        return GPU_KEEP_EV_LOST;
    case GPU_KEEP_COOL:
        if (now >= k->t_state && now - k->t_state >= k->cool_ns) k->state = GPU_KEEP_IDLE;
        return GPU_KEEP_EV_NONE;
    default:   // GPU_KEEP_DONE: until the hold shortens and holds
        return GPU_KEEP_EV_NONE;
    }
}

// Mode 2 step: proactive 60-fps anti-downclock nudge (only runs when boost_en != 0, !longer, p_min <= 20 ms, and boost_allowed != 0).
static inline int nvn_gpu_keep_boost_step(nvn_gpu_keep *k, uint64_t now, double gpu_recent_ms, int boost_allowed) {
    if (!k->boost_en || !(k->p_min > 0) || k->p_min > 0.020 || nvn_gpu_keep_longer(k)) {
        if (k->bstate == GPU_KEEP_PROBE) { k->bstate = GPU_KEEP_IDLE; return GPU_KEEP_EV_STOPPED; }
        return GPU_KEEP_EV_NONE;
    }
    const double hi_ms = k->p_min * 1e3 * GPU_KEEP_BOOST_HI;
    const double lo_ms = k->p_min * 1e3 * GPU_KEEP_BOOST_LO;
    switch (k->bstate) {
    case GPU_KEEP_IDLE:
        if (gpu_recent_ms > 0 && gpu_recent_ms <= lo_ms) {
            if (!k->bt_low) k->bt_low = now;
            else if (now >= k->bt_low && now - k->bt_low >= GPU_KEEP_HOLD_NS) k->bcool_ns = 0;
        } else {
            k->bt_low = 0;
        }
        if (boost_allowed && gpu_recent_ms > hi_ms) {
            k->bstate = GPU_KEEP_PROBE; k->bt_state = now; k->bt_low = 0; k->bprobes++;
            return GPU_KEEP_EV_START;
        }
        return GPU_KEEP_EV_NONE;
    case GPU_KEEP_PROBE:
        if (!boost_allowed) { k->bstate = GPU_KEEP_IDLE; return GPU_KEEP_EV_STOPPED; }
        if (gpu_recent_ms > 0 && gpu_recent_ms <= lo_ms) {
            k->bstate = GPU_KEEP_IDLE; k->bwon++; k->bcool_ns = 0; k->bt_low = now;
            return GPU_KEEP_EV_WON;
        }
        if (now < k->bt_state || now - k->bt_state < GPU_KEEP_BOOST_NS) return GPU_KEEP_EV_NONE;
        k->blost++; k->bstate = GPU_KEEP_COOL; k->bt_state = now;
        k->bcool_ns = k->bcool_ns ? (k->bcool_ns * 2 < GPU_KEEP_BOOST_COOL_MAX ? k->bcool_ns * 2 : GPU_KEEP_BOOST_COOL_MAX) : GPU_KEEP_BOOST_COOL_NS;
        return GPU_KEEP_EV_LOST;
    case GPU_KEEP_COOL:
        if (gpu_recent_ms > 0 && gpu_recent_ms <= lo_ms) {
            if (!k->bt_low) k->bt_low = now;
            else if (now >= k->bt_low && now - k->bt_low >= GPU_KEEP_HOLD_NS) { k->bcool_ns = 0; k->bstate = GPU_KEEP_IDLE; }
        } else {
            k->bt_low = 0;
        }
        if (k->bstate == GPU_KEEP_COOL && now >= k->bt_state && now - k->bt_state >= k->bcool_ns) k->bstate = GPU_KEEP_IDLE;
        return GPU_KEEP_EV_NONE;
    default:
        k->bstate = GPU_KEEP_IDLE;
        return GPU_KEEP_EV_NONE;
    }
}
