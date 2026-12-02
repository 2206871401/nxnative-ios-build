#!/usr/bin/env python3
"""Backport safe, DMSH_CHAIN-preserving NVN frame-pacing & GPU-DVFS performance fixes onto upstream cf43fe4.

All patches live strictly in host runtime C/ObjC + launcher settings (dm/gfx/nvn/ + dm/games/settings.tsv):
- ZERO shader compiler / translation chain files touched -> DMSH_CHAIN ("289e751de886") and --inputs stay byte-identical.
- 100% compatible with existing Documents/GameData, Documents/Shaders (b-289e751de886.img, applegpu_g19p.mtl4a),
  and all 3 companion dylibs (_g_mod, _g_nmod, _dm_cheats_keys, __DATA,swforce).

Included fixes:
1. Upstream 5a855a5 + 606b8ed (nvn_fstep.h + hle_nvn.c):
   - Isolate CPU-failed probes and bound stale GPU ratio suppression (rhold retry + clear after 8 s hold).
   - Guard post-step 8-present snapshot lag (nvn_fstep_screen) and clamp failed probes (pk) to prevent 1->2->3 (20 fps) cascades.
2. Upstream e227582 adapted for iOS + opt-in Mode 2 boost (nvn_gpu_keep.h + nvn_mtl.m + settings.tsv):
   - DM_GPU_KEEP=on (default): reactive 30-fps recovery — runs tiny 32-thread compute bursts while rx_inflight()==0
     during 30-fps holds (gated on thermalState < Serious and !lowPowerModeEnabled) to lift Apple Silicon GPU clocks
     out of iOS DVFS's 30-fps floor in ~0.3-0.7 s instead of stalling 11-21 s. Zero overhead at 60 fps.
   - DM_GPU_KEEP=boost (opt-in): also runs strictly bounded <=1.5 s anti-downclock nudges at 60 fps ONLY when
     thermalState == Nominal (0) and recent GPU > 72% of frame (12.0 ms), lifting halved clocks back up (e.g. 13.1->6.5 ms)
     with immediate win-stop (<= 10.3 ms) and 10->60 s exponential backoff if GPU is already maxed.
   - DM_GPU_KEEP=off: completely disabled.
3. Upstream c14e533 pass-split fix (nvn_rec.h + nvn_mtl.m):
   - Track queued encode-thread commits (g_rx_queued / rx_work_pending) so pass_split_try() does not fire redundant
     second splits before split #1 commits.
4. Upstream 98852cc hot-path replay arg reuse (nvn_mtl.m):
   - Avoid args_dirty_all() on every graphics program switch and allow bindless pool bindings in args_cbuf_only().
5. Upstream 5478086 sampler fast-path & lifetime fix (nvn_mtl.m):
   - Skip identical no-op mtl_reg_samp re-registrations and defer-release replaced MTLSamplerState objects behind
     in-flight Metal 4 submissions via defer_obj_at().
"""
import shutil
from pathlib import Path

PERF_DIR = Path(__file__).resolve().parent / "nvn_perf"


def _replace_once(text: str, old: str, new: str, label: str) -> str:
    count = text.count(old)
    assert count == 1, f"[nvn-perf] Anchor mismatch ({count} hits) for: {label}"
    return text.replace(old, new, 1)


def patch_hle_nvn_c(hle_path: Path):
    text = hle_path.read_text(encoding="utf-8")

    text = _replace_once(
        text,
        "static nvn_fgpu g_fg;   // the GPU time at kmin and at the current hold (nvn_fstep_gpu_slowed)",
        "static nvn_fgpu g_fg;   // the GPU time at kmin and at the current hold (nvn_fstep_gpu_slowed)\n"
        "static nvn_fstep_screen g_fscr;   // post-step snapshot-lag epoch guard (nvn_fstep.h, upstream 606b8ed)",
        "hle_nvn.c g_fg",
    )

    text = _replace_once(
        text,
        "    int cslow = fstep_cpu_slowed(o->presents), gslow = nvn_fstep_gpu_slowed(&g_fg, gpu, &g_fs, kmin) && gok;",
        "    int cslow = fstep_cpu_slowed(o->presents), graw = nvn_fstep_gpu_slowed(&g_fg, gpu, &g_fs, kmin), gslow = gok ? graw : FSTEP_SLOW_NONE;",
        "hle_nvn.c gslow",
    )

    old_scr = """    if (mtl_snap_on() && mtl_link_active() && !mtl_link_stalled() && o->presents > 9) {   // (frames the stall fallback drops say nothing about the game: judged by cost then)
        uint64_t pn = o->presents - 8; double a = mtl_presented_time(pn), b = mtl_presented_time(pn - 1);
        if (a < 0) g_fs.screen = 2; else if (a > 0 && b > 0) g_fs.screen = (a - b) * 1e3 > 1.25 * pres_expect_ms(pn) ? 2 : 1;
        static uint16_t slow_bits; static int slow_k; int k = g_fs.k ? g_fs.k : kmin;
        if (k != slow_k) { slow_k = k; slow_bits = 0; }   // judged against the hold in force, not the frames before a step
        slow_bits = (uint16_t)(slow_bits << 1 | (shown > k + FSTEP_LATE * kv));
        if (__builtin_popcount(slow_bits) >= 12) g_fs.screen = 2;
    }"""
    new_scr = """    if (mtl_snap_on() && mtl_link_active() && !mtl_link_stalled() && o->presents > 9) {   // (frames the stall fallback drops say nothing about the game: judged by cost then)
        uint64_t pn = o->presents - 8; int k = g_fs.k ? g_fs.k : kmin;
        g_fs.screen = nvn_fstep_screen_verdict(&g_fscr, pn, mtl_presented_time(pn), mtl_presented_time(pn - 1), pres_expect_ms(pn), shown > k + FSTEP_LATE * kv);
    }"""
    text = _replace_once(text, old_scr, new_scr, "hle_nvn.c snapshot screen verdict")

    text = _replace_once(
        text,
        "    int n = nvn_fstep_next(&g_fs, shown, cost, kmin, kmax, fixed, cslow || gslow);",
        "    int n = nvn_fstep_next(&g_fs, shown, cost, kmin, kmax, fixed, cslow ? FSTEP_SLOW_FAST : gslow);\n"
        "    nvn_fstep_screen_note_hold(&g_fscr, g_fs.k, o->presents);",
        "hle_nvn.c nvn_fstep_next call",
    )

    old_log = """        double gr = nvn_fgpu_ratio(&g_fg);   // the failed probes' ratio: the scene's time at kmin is cur over it
        if (gslow && gr > 0) w += snprintf(why + w, sizeof why - w, ", GPU %.2f at hold %d, %.2f at hold %d by the failed probes", g_fg.cur, g_fg.k, g_fg.cur / gr, kmin);
        else if (gslow) w += snprintf(why + w, sizeof why - w, ", GPU %.2f× its time at hold %d", g_fg.cur / g_fg.ref, kmin);
        if (w >= (int)sizeof why) w = sizeof why - 1;
        if (nvn_fstep_same(&g_fs)) w += snprintf(why + w, sizeof why - w, ", cost %.2f× the cost that held hold %d", g_fs.ccur / g_fs.cref, kmin);
        if (w >= (int)sizeof why) w = sizeof why - 1;   // snprintf returns the length it would have written
        if (g_fs.uprobe == 1) snprintf(why + w, sizeof why - w, ", GPU fits a shorter hold, frames not waiting in the pacing");
        else if (g_fs.uprobe == 2 && gr > 0) snprintf(why + w, sizeof why - w, ", GPU %.2f at hold %d, %.2f at hold %d by the failed probes, which fits hold %d", g_fg.cur, g_fg.k, g_fg.cur / gr, kmin, g_fs.k);"""
    new_log = """        double gr = nvn_fgpu_ratio(&g_fg);   // the failed probes' ratio: the scene's time at kmin is cur over it
        const char *gcpu = gslow == FSTEP_SLOW_BACKOFF ? " (after CPU-failed probe)" : "";
        if ((gslow == FSTEP_SLOW_FAST || gslow == FSTEP_SLOW_BACKOFF) && gr > 0) w += snprintf(why + w, sizeof why - w, ", GPU %.2f at hold %d, %.2f at hold %d by the failed probes%s", g_fg.cur, g_fg.k, g_fg.cur / gr, kmin, gcpu);
        else if (gslow == FSTEP_SLOW_FAST || gslow == FSTEP_SLOW_BACKOFF) w += snprintf(why + w, sizeof why - w, ", GPU %.2f× its time at hold %d%s", g_fg.cur / g_fg.ref, kmin, gcpu);
        if (w >= (int)sizeof why) w = sizeof why - 1;
        if (nvn_fstep_same(&g_fs)) w += snprintf(why + w, sizeof why - w, ", cost %.2f× the cost that held hold %d", g_fs.ccur / g_fs.cref, kmin);
        if (w >= (int)sizeof why) w = sizeof why - 1;   // snprintf returns the length it would have written
        if (g_fs.uprobe == 1 && nvn_fstep_unpaced(&g_fs)) snprintf(why + w, sizeof why - w, ", GPU fits a shorter hold, frames not waiting in the pacing");
        else if (g_fs.uprobe == 2 && gr > 0) snprintf(why + w, sizeof why - w, ", GPU %.2f at hold %d, %.2f at hold %d by the failed probes, which fits hold %d", g_fg.cur, g_fg.k, g_fg.cur / gr, kmin, g_fs.k);
        else if (g_fs.uprobe == 3 && gr > 0) snprintf(why + w, sizeof why - w, ", GPU %.2f at hold %d, %.2f at hold %d by the failed probes (re-check)", g_fg.cur, g_fg.k, g_fg.cur / gr, kmin);"""
    text = _replace_once(text, old_log, new_log, "hle_nvn.c probe why log")

    old_probe_log = """        char gm[96] = "";
        if (g_fg.pn >= FSTEP_GPU_PN) snprintf(gm, sizeof gm, "; GPU %.2f at hold %d after its grace", g_fg.post, kmin);   // set against the longer hold before and after it (nvn_fgpu.ratio_at)"""
    new_probe_log = """        char gm[128] = "";
        if (g_fg.pn >= FSTEP_GPU_PN) snprintf(gm, sizeof gm, "; GPU %.2f at hold %d after its grace%s", g_fg.post, kmin, !g_fs.probe && g_fg.post <= kmin ? " (fits hold, ratio not updated)" : "");   // set against the longer hold before and after it (nvn_fgpu.ratio_at)"""
    text = _replace_once(text, old_probe_log, new_probe_log, "hle_nvn.c probe result log")

    hle_path.write_text(text, encoding="utf-8")
    print("[nvn-perf] Patched hle_nvn.c (5a855a5 + 606b8ed)")


def patch_nvn_rec_h(rec_path: Path):
    text = rec_path.read_text(encoding="utf-8")

    text = _replace_once(
        text,
        "static id<MTLSharedEvent> g_rx_ev; static _Atomic uint64_t g_rx_seq, g_rx_need_fence;",
        "static id<MTLSharedEvent> g_rx_ev; static _Atomic uint64_t g_rx_seq, g_rx_need_fence, g_rx_queued;",
        "nvn_rec.h g_rx_queued",
    )

    text = _replace_once(
        text,
        "static int rx_busy(void) { return rx_inflight() > 0; }",
        "static int rx_busy(void) { return rx_inflight() > 0; }\n"
        "static int rx_work_pending(void) { return atomic_load_explicit(&g_rx_queued, memory_order_acquire) > 0 || rx_inflight() > 0; }",
        "nvn_rec.h rx_work_pending",
    )

    text = _replace_once(
        text,
        "    rx_mark_locked();\n    pthread_mutex_unlock(&g_res_commit_mu);\n    if (cur) g_rx_cb = nil;",
        "    rx_mark_locked();\n    pthread_mutex_unlock(&g_res_commit_mu);\n"
        "    atomic_fetch_sub_explicit(&g_rx_queued, (uint64_t)nb, memory_order_release);\n"
        "    if (cur) g_rx_cb = nil;",
        "nvn_rec.h rx_commit decrement g_rx_queued",
    )

    text = _replace_once(
        text,
        "    if ([cb isKindOfClass:[DmRecCB class]]) { rec_t *r = rec_put(RO_COMMIT, 1); r->a[0] = rec_obj(fb); r->a[2] = ubc_head(); r->a[5] = (uint64_t)end; return; }",
        "    if ([cb isKindOfClass:[DmRecCB class]]) {\n"
        "        atomic_fetch_add_explicit(&g_rx_queued, 1, memory_order_release);\n"
        "        rec_t *r = rec_put(RO_COMMIT, 1); r->a[0] = rec_obj(fb); r->a[2] = ubc_head(); r->a[5] = (uint64_t)end;\n"
        "        return;\n"
        "    }",
        "nvn_rec.h rec_commit increment g_rx_queued",
    )

    rec_path.write_text(text, encoding="utf-8")
    print("[nvn-perf] Patched nvn_rec.h (c14e533 queued pass-split tracking)")


GPU_KEEP_IMPL = r"""
// GPU clock keeper (upstream e227582 adapted for iOS + opt-in Mode 2 proactive 60-fps anti-downclock boost).
// DM_GPU_KEEP=on (default, 1): reactive recovery when held at 30 fps; zero overhead at 60 fps.
// DM_GPU_KEEP=boost (2): also runs strictly bounded <=1.5 s anti-downclock nudges at 60 fps when thermalState == Nominal
//   and recent GPU time rose above 72% of 16.67 ms (12.0 ms), lifting halved Apple Silicon clocks back up.
// DM_GPU_KEEP=off (0): completely disabled.
enum { GK_SPIN = 35000, GK_SPIN_BOOST = 17500, GK_LINES = 40 };
#define GK_TICK_NS 50000000ull
#define GK_PRESENT_NS 250000000ull
static nvn_gpu_keep g_gk;   // under g_gk_mu
static pthread_mutex_t g_gk_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_gk_cv = PTHREAD_COND_INITIALIZER, g_gk_idle_cv = PTHREAD_COND_INITIALIZER;
static _Atomic int g_gk_mode, g_gk_stop;   // g_gk_mode: 0=off, 1=on (reactive), 2=boost (reactive + Nominal 60fps anti-downclock)
static _Atomic uint64_t g_gk_present_ns;
static int g_gk_started, g_gk_joined, g_gk_busy, g_gk_bg_sleep;   // under g_gk_mu
static dispatch_semaphore_t g_gk_done;             // under g_gk_mu
static void *gpu_keep_main(void *arg);
static void gpu_keep_note(double period) {   // present_now, each present
    int mode = atomic_load_explicit(&g_gk_mode, memory_order_relaxed);
    if (!mode) return;
    uint64_t now = now_ns();
    atomic_store_explicit(&g_gk_present_ns, now, memory_order_relaxed);
    pthread_mutex_lock(&g_gk_mu);
    int was = nvn_gpu_keep_longer(&g_gk);
    int had_pmin = g_gk.p_min > 0;
    nvn_gpu_keep_period(&g_gk, period, now);
    int now_longer = nvn_gpu_keep_longer(&g_gk);
    int need_thread = now_longer || (mode >= 2 && g_gk.p_min > 0);
    int wake = (was != now_longer) || (mode >= 2 && !had_pmin && g_gk.p_min > 0) || g_gk_bg_sleep;
    g_gk_bg_sleep = 0;
    if (need_thread && !g_gk_started && !atomic_load(&g_gk_stop)) {
        g_gk_done = dispatch_semaphore_create(0);
        pthread_t th;
        if (!pthread_create(&th, NULL, gpu_keep_main, NULL)) {
            pthread_detach(th); g_gk_started = 1; atexit(gpu_keep_quit);
        } else {
            g_gk_done = nil; atomic_store(&g_gk_mode, 0); MLOG("[RED] GPU clock keeper: cannot start its thread; off");
        }
    }
    int signal = wake && g_gk_started;
    pthread_mutex_unlock(&g_gk_mu);
    if (signal) pthread_cond_signal(&g_gk_cv);
}
static void gpu_keep_wake(void) {
    if (!atomic_load_explicit(&g_gk_mode, memory_order_relaxed)) return;
    pthread_mutex_lock(&g_gk_mu);
    if (g_gk_started) pthread_cond_broadcast(&g_gk_cv);
    pthread_mutex_unlock(&g_gk_mu);
}
static void gpu_keep_drain(void) {
    pthread_mutex_lock(&g_gk_mu);
    while (g_gk_busy) pthread_cond_wait(&g_gk_idle_cv, &g_gk_mu);
    pthread_mutex_unlock(&g_gk_mu);
}
static const char GK_WHY_SERIOUS[] = "the thermal state is serious", GK_WHY_LOW_POWER[] = "Low Power Mode is on";
static const char *gk_allowed(uint64_t now, int *out_thermal) {   // NULL when reactive keeper may run, else why not
    NSProcessInfo *pi = NSProcessInfo.processInfo;
    int th = (int)pi.thermalState;
    if (out_thermal) *out_thermal = th;
    if (dm_focus_now() != 1) return "the app is not focused";
    if (front_window_covered()) return "the window is covered";
    if (atomic_load(&g_present_suspended)) return "graphics are suspended";
    if (atomic_load(&g_present_discard)) return "the app is being suspended";
    if (atomic_load(&g_gpu_lost)) return "GPU access was revoked";
    uint64_t p = atomic_load_explicit(&g_gk_present_ns, memory_order_relaxed);
    if (p < now && now - p > GK_PRESENT_NS) return "nothing is presented";
    if (th >= (int)NSProcessInfoThermalStateSerious) return GK_WHY_SERIOUS;
    if (pi.lowPowerModeEnabled) return GK_WHY_LOW_POWER;
    return NULL;
}
static int gk_why_held(const char *why) { return why == GK_WHY_SERIOUS || why == GK_WHY_LOW_POWER; }
static double gk_gpu_ms_win(uint64_t count) {
    uint64_t f = atomic_load(&g_cur_frame); double sum = 0; int n = 0;
    for (uint64_t d = 8; d < 8 + count && f > d; d++) { double g = mtl_gpu_ms(f - d); if (g >= 0) { sum += g; n++; } }
    return n >= 4 ? sum / n : -1;
}
static void gk_log(int ev, const nvn_gpu_keep *k, double gpu, const char *why, double spun_ms, double probe_s, int thermal) {
    static unsigned lines;
    if (ev == GPU_KEEP_EV_NONE || (lines++ >= GK_LINES && (k->probes & (k->probes - 1)))) return;
    double f = k->period * 1e3, s = k->p_min * 1e3;
    if (ev == GPU_KEEP_EV_START) MLOG("GPU clock keeper: probe %u: frames held %.1f ms against %.1f ms at the shortest, GPU %.1f ms, thermal %d; keeping GPU busy",
                                      k->probes, f, s, gpu, thermal);
    else if (ev == GPU_KEEP_EV_WON) MLOG("GPU clock keeper: probe %u won: frames back to %.1f ms after %.1f s, %.0f ms spun (%u won, %u lost)", k->probes, f, probe_s, spun_ms, k->won, k->lost);
    else if (ev == GPU_KEEP_EV_LOST) MLOG("GPU clock keeper: probe %u lost: still held %.1f ms, GPU %.1f ms, %.0f ms spun; %s (%u won, %u lost)", k->probes, f, gpu, spun_ms,
                                          k->state == GPU_KEEP_DONE ? "done until hold shortens" : "backing off", k->won, k->lost);
    else if (ev == GPU_KEEP_EV_SCRIPTED) MLOG("GPU clock keeper: probe %u stopped: scripted hold %.1f ms (%.1fx shortest)", k->probes, f, f / s);
    else MLOG("GPU clock keeper: probe %u stopped: %s", k->probes, why ? why : "?");
}
static void gk_log_boost(int ev, const nvn_gpu_keep *k, double gpu, double spun_ms, int thermal) {
    static unsigned blines;
    if (ev == GPU_KEEP_EV_NONE || (blines++ >= GK_LINES && (k->bprobes & (k->bprobes - 1)))) return;
    if (ev == GPU_KEEP_EV_START) MLOG("GPU clock keeper (boost): nudge %u started at 60 fps: GPU %.1f ms, thermal %d", k->bprobes, gpu, thermal);
    else if (ev == GPU_KEEP_EV_WON) MLOG("GPU clock keeper (boost): nudge %u won: GPU dropped to %.1f ms after %.0f ms spun (%u won, %u lost)", k->bprobes, gpu, spun_ms, k->bwon, k->blost);
    else if (ev == GPU_KEEP_EV_LOST) MLOG("GPU clock keeper (boost): nudge %u lost: GPU %.1f ms after %.0f ms spun; cooling %.0f s (%u won, %u lost)", k->bprobes, gpu, spun_ms, k->bcool_ns / 1e9, k->bwon, k->blost);
    else MLOG("GPU clock keeper (boost): nudge %u stopped (thermal %d / paused)", k->bprobes, thermal);
}
static void *gpu_keep_main(void *arg) {
    (void)arg; pthread_setname_np("dm-gpu-keep");
    id<MTLComputePipelineState> ps = nil; id<MTLCommandQueue> q = nil; id<MTLBuffer> o = nil;
    uint64_t next = 0, probe_t0 = 0, spun_ns = 0, bspun_ns = 0;
    int spin_hold = 0, spin_boost = 0, held = 0; unsigned held_lines = 0;
    while (!atomic_load(&g_gk_stop)) { @autoreleasepool {
        uint64_t now = now_ns();
        if (now >= next) {
            int thermal = 0;
            const char *why = gk_allowed(now, &thermal);
            double gpu30 = gk_gpu_ms_win(30);
            int mode = atomic_load_explicit(&g_gk_mode, memory_order_relaxed);
            double gpu12 = mode >= 2 ? gk_gpu_ms_win(12) : -1;
            int boost_ok = !why && thermal == (int)NSProcessInfoThermalStateNominal;
            pthread_mutex_lock(&g_gk_mu);
            int ev = nvn_gpu_keep_step(&g_gk, now, gpu30, !why);
            int bev = nvn_gpu_keep_boost_step(&g_gk, now, gpu12, boost_ok);
            nvn_gpu_keep k = g_gk;
            spin_hold = nvn_gpu_keep_spin(&g_gk);
            spin_boost = nvn_gpu_keep_boost_spin(&g_gk);
            pthread_mutex_unlock(&g_gk_mu);
            if ((ev == GPU_KEEP_EV_START || bev == GPU_KEEP_EV_START) && !ps) {
                NSError *e = nil;
                id<MTLLibrary> lib = [g_dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\nkernel void dm_keep(device float *o [[buffer(0)]], constant uint &n [[buffer(1)]], uint t [[thread_position_in_grid]]) { float x = t; for (uint i = 0; i < n; i++) x = fma(x, 1.0000001f, 0.5f); if (x == 12345.f) o[t] = x; }\n" options:nil error:&e];
                id<MTLFunction> fn = lib ? [lib newFunctionWithName:@"dm_keep"] : nil;
                ps = fn ? [g_dev newComputePipelineStateWithFunction:fn error:&e] : nil;
                q = ps ? [g_dev newCommandQueue] : nil;
                o = q ? [g_dev newBufferWithLength:4096 options:MTLResourceStorageModePrivate] : nil;
                if (!ps || !q || !o) {
                    atomic_store(&g_gk_mode, 0); MLOG("[RED] GPU clock keeper: cannot make its kernel (%s); off", e ? e.localizedDescription.UTF8String : "no error");
                    break;
                }
                uint64_t t_ready = now_ns();
                pthread_mutex_lock(&g_gk_mu);
                if (g_gk.state == GPU_KEEP_PROBE) g_gk.t_state = t_ready;
                if (g_gk.bstate == GPU_KEEP_PROBE) g_gk.bt_state = t_ready;
                pthread_mutex_unlock(&g_gk_mu);
                if (ev == GPU_KEEP_EV_START) { probe_t0 = t_ready; spun_ns = 0; }
                if (bev == GPU_KEEP_EV_START) bspun_ns = 0;
                if (atomic_load(&g_gk_stop)) break;
            } else {
                if (ev == GPU_KEEP_EV_START) { probe_t0 = now; spun_ns = 0; }
                if (bev == GPU_KEEP_EV_START) bspun_ns = 0;
            }
            gk_log(ev, &k, gpu30, why, spun_ns / 1e6, now >= probe_t0 ? (now - probe_t0) / 1e9 : 0, thermal);
            gk_log_boost(bev, &k, gpu12, bspun_ns / 1e6, thermal);
            if (nvn_gpu_keep_longer(&k)) {
                int h = gk_why_held(why);
                if (h != held && held_lines++ < GK_LINES * 2) {
                    if (h) MLOG("GPU clock keeper: held back: %s (thermal %d); frames held %.1f ms, GPU %.1f ms", why, thermal, k.period * 1e3, gpu30);
                    else MLOG("GPU clock keeper: no longer held back by heat or Low Power Mode (thermal %d)", thermal);
                }
                held = h;
            }
            int spinning = spin_hold || spin_boost;
            if (!spinning) {
                int bg = dm_focus_now() != 1 || atomic_load(&g_present_suspended) || atomic_load(&g_present_discard) || atomic_load(&g_gpu_lost);
                pthread_mutex_lock(&g_gk_mu);
                int still_spin = nvn_gpu_keep_spin(&g_gk) || nvn_gpu_keep_boost_spin(&g_gk);
                if (atomic_load(&g_gk_stop) || still_spin) {}
                else if (bg || (!nvn_gpu_keep_longer(&g_gk) && mode < 2)) {
                    if (bg) g_gk_bg_sleep = 1;
                    pthread_cond_wait(&g_gk_cv, &g_gk_mu);
                } else {
                    struct timespec ts = {0, (long)(nvn_gpu_keep_longer(&g_gk) ? GK_TICK_NS * 4 : GK_TICK_NS * 5)};
                    pthread_cond_timedwait_relative_np(&g_gk_cv, &g_gk_mu, &ts);
                }
                pthread_mutex_unlock(&g_gk_mu);
            }
            next = spinning ? now_ns() + GK_TICK_NS : 0;
            continue;
        }
        if (!spin_hold && !spin_boost) continue;
        if (rx_inflight() > 0) { usleep(500); continue; }   // the game's work keeps the GPU busy itself
        pthread_mutex_lock(&g_gk_mu);
        int is_hold = nvn_gpu_keep_spin(&g_gk);
        int is_boost = !is_hold && nvn_gpu_keep_boost_spin(&g_gk);
        int abort_spin = atomic_load(&g_gk_stop) || atomic_load(&g_present_suspended) || atomic_load(&g_present_discard) || atomic_load(&g_gpu_lost) || !(is_hold || is_boost);
        if (!abort_spin) g_gk_busy = 1;
        pthread_mutex_unlock(&g_gk_mu);
        if (abort_spin) { next = 0; continue; }
        uint32_t n = is_hold ? GK_SPIN : GK_SPIN_BOOST;
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLComputeCommandEncoder> ce = cb ? [cb computeCommandEncoder] : nil;
        if (!ce) {
            pthread_mutex_lock(&g_gk_mu); g_gk_busy = 0; pthread_cond_broadcast(&g_gk_idle_cv); pthread_mutex_unlock(&g_gk_mu);
            atomic_store(&g_gk_mode, 0); MLOG("[RED] GPU clock keeper: cannot encode spin command buffer; off");
            break;
        }
        [ce setComputePipelineState:ps]; [ce setBuffer:o offset:0 atIndex:0]; [ce setBytes:&n length:4 atIndex:1];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)]; [ce endEncoding];
        uint64_t t0 = now_ns(); [cb commit]; [cb waitUntilCompleted];
        uint64_t dt = now_ns() - t0;
        if (is_hold) spun_ns += dt; else bspun_ns += dt;
        NSError *err = cb.error;
        pthread_mutex_lock(&g_gk_mu); g_gk_busy = 0; pthread_cond_broadcast(&g_gk_idle_cv); pthread_mutex_unlock(&g_gk_mu);
        if (err) {
            MLOG("[RED] GPU clock keeper: spin command buffer failed (%s); off", err.localizedDescription.UTF8String);
            gpu_lost_check(err, "GPU clock keeper");
            atomic_store(&g_gk_mode, 0);
            break;
        }
    } }
    dispatch_semaphore_signal(g_gk_done);
    return NULL;
}
static void gpu_keep_quit(void) {
    pthread_mutex_lock(&g_gk_mu);
    atomic_store(&g_gk_stop, 1);
    int wait = g_gk_started && !g_gk_joined;
    if (wait) g_gk_joined = 1;
    dispatch_semaphore_t done = wait ? g_gk_done : nil;
    if (g_gk_started) pthread_cond_broadcast(&g_gk_cv);
    pthread_mutex_unlock(&g_gk_mu);
    if (done && dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC)))
        MLOG("GPU clock keeper: its thread did not stop within 200 ms at quit");
}
static void gpu_keep_init(void) {
    const char *e = getenv("DM_GPU_KEEP");
    int mode = 1;   // default: reactive 30-fps DVFS recovery (zero overhead at 60 fps)
    if (e && (!strcmp(e, "0") || !strcmp(e, "off"))) mode = 0;
    else if (e && (!strcmp(e, "2") || !strcmp(e, "boost"))) mode = 2;
    pthread_mutex_lock(&g_gk_mu);
    g_gk.boost_en = (mode >= 2);
    pthread_mutex_unlock(&g_gk_mu);
    atomic_store(&g_gk_mode, mode);
    if (mode == 0) MLOG("GPU clock keeper: off (DM_GPU_KEEP=off)");
    else if (mode == 1) MLOG("GPU clock keeper: on (reactive 30-fps recovery; DM_GPU_KEEP=on|boost|off)");
    else MLOG("GPU clock keeper: boost (reactive 30-fps recovery + Nominal-only 60-fps anti-downclock; DM_GPU_KEEP=boost)");
}
"""


def patch_nvn_mtl_m(mtl_path: Path):
    text = mtl_path.read_text(encoding="utf-8")

    # 1. Include nvn_gpu_keep.h + forward declarations
    text = _replace_once(
        text,
        '#include "nvn_present_history.h"',
        '#include "nvn_present_history.h"\n#include "nvn_gpu_keep.h"\n'
        "static void gpu_keep_init(void), gpu_keep_note(double period), gpu_keep_wake(void), gpu_keep_drain(void), gpu_keep_quit(void);",
        "nvn_mtl.m include nvn_gpu_keep.h",
    )

    # 2. gpu_lost_check wakes keeper
    text = _replace_once(
        text,
        '    front_gpu_lost();\n}\n// DM_TEST_GPU_LOST=n',
        '    gpu_keep_wake();\n    front_gpu_lost();\n}\n// DM_TEST_GPU_LOST=n',
        "nvn_mtl.m gpu_lost_check",
    )

    # 3. mtl_init_once initializes keeper
    text = _replace_once(
        text,
        "    rop_f16_probe();\n    udc_selftest();\n}",
        "    rop_f16_probe();\n    udc_selftest();\n    gpu_keep_init();\n}",
        "nvn_mtl.m mtl_init_once",
    )

    # 4. mtl_suspend_drain drains any active spin before backgrounding
    text = _replace_once(
        text,
        "        present_suspend_wait();\n        snap_drain(0);",
        "        present_suspend_wait();\n        gpu_keep_drain();\n        snap_drain(0);",
        "nvn_mtl.m mtl_suspend_drain",
    )

    # 5. mtl_reg_samp (upstream 5478086): skip identical no-op re-registrations + defer-release old sampler states
    old_samp = """void mtl_reg_samp(int sid, const samp_par *sp) {
    int id_ = sid; if (id_ < 0) return;
    os_unfair_lock_lock(&g_rmu);
    if (id_ >= g_nsreg) { int n = id_ + 256; g_sreg = realloc_or_die(g_sreg, n * sizeof *g_sreg, "the sampler registrations"); g_sreg_ok = realloc_or_die(g_sreg_ok, n, "the sampler registrations"); g_sview = realloc_or_die(g_sview, n * sizeof *g_sview, "the sampler registrations"); g_srid = realloc_or_die(g_srid, n * sizeof *g_srid, "the sampler registrations");
        g_sview_w = realloc_or_die(g_sview_w, n * sizeof *g_sview_w, "the sampler registrations"); g_srid_w = realloc_or_die(g_srid_w, n * sizeof *g_srid_w, "the sampler registrations"); g_sbk = realloc_or_die(g_sbk, n * sizeof *g_sbk, "the sampler registrations");
        memset(g_sreg_ok + g_nsreg, 0, n - g_nsreg); memset(g_sview + g_nsreg, 0, (n - g_nsreg) * sizeof *g_sview); memset(g_srid + g_nsreg, 0, (n - g_nsreg) * sizeof *g_srid);
        memset(g_sview_w + g_nsreg, 0, (n - g_nsreg) * sizeof *g_sview_w); memset(g_srid_w + g_nsreg, 0, (n - g_nsreg) * sizeof *g_srid_w); g_nsreg = n; }
    if (g_sview[id_]) { CFRelease(g_sview[id_]); g_sview[id_] = NULL; g_srid[id_] = 0; }
    if (g_sview_w[id_]) { CFRelease(g_sview_w[id_]); g_sview_w[id_] = NULL; g_srid_w[id_] = 0; }
    g_sreg[id_] = *sp; g_sreg_ok[id_] = 1;
    int bn, bw; float k[4]; const uint8_t wrap[3] = {sp->ws, sp->wt, sp->wr};
    if (nvn_border(sp->border, wrap, sp->reduction, &bn, &bw, k)) atomic_store(&g_border_any, 1);
    reg_bump(id_, 1);
    os_unfair_lock_unlock(&g_rmu);
}"""
    new_samp = """void mtl_reg_samp(int sid, const samp_par *sp) {
    int id_ = sid; if (id_ < 0) return;
    void *old[2]; int nold = 0;
    os_unfair_lock_lock(&g_rmu);
    if (!sp && (id_ >= g_nsreg || !g_sreg_ok[id_])) { os_unfair_lock_unlock(&g_rmu); return; }
    if (sp && id_ < g_nsreg && g_sreg_ok[id_] && !memcmp(&g_sreg[id_], sp, sizeof *sp)) { os_unfair_lock_unlock(&g_rmu); return; }
    if (id_ >= g_nsreg) { int n = id_ + 256; g_sreg = realloc_or_die(g_sreg, n * sizeof *g_sreg, "the sampler registrations"); g_sreg_ok = realloc_or_die(g_sreg_ok, n, "the sampler registrations"); g_sview = realloc_or_die(g_sview, n * sizeof *g_sview, "the sampler registrations"); g_srid = realloc_or_die(g_srid, n * sizeof *g_srid, "the sampler registrations");
        g_sview_w = realloc_or_die(g_sview_w, n * sizeof *g_sview_w, "the sampler registrations"); g_srid_w = realloc_or_die(g_srid_w, n * sizeof *g_srid_w, "the sampler registrations"); g_sbk = realloc_or_die(g_sbk, n * sizeof *g_sbk, "the sampler registrations");
        memset(g_sreg_ok + g_nsreg, 0, n - g_nsreg); memset(g_sview + g_nsreg, 0, (n - g_nsreg) * sizeof *g_sview); memset(g_srid + g_nsreg, 0, (n - g_nsreg) * sizeof *g_srid);
        memset(g_sview_w + g_nsreg, 0, (n - g_nsreg) * sizeof *g_sview_w); memset(g_srid_w + g_nsreg, 0, (n - g_nsreg) * sizeof *g_srid_w); g_nsreg = n; }
    if (g_sview[id_]) { old[nold++] = g_sview[id_]; g_sview[id_] = NULL; g_srid[id_] = 0; }
    if (g_sview_w[id_]) { old[nold++] = g_sview_w[id_]; g_sview_w[id_] = NULL; g_srid_w[id_] = 0; }
    g_sreg_ok[id_] = sp != NULL;
    if (sp) {
        g_sreg[id_] = *sp;
        int bn, bw; float k[4]; const uint8_t wrap[3] = {sp->ws, sp->wt, sp->wr};
        if (nvn_border(sp->border, wrap, sp->reduction, &bn, &bw, k)) atomic_store(&g_border_any, 1);
    }
    reg_bump(id_, 1);
    os_unfair_lock_unlock(&g_rmu);
    if (nold) {
        atomic_thread_fence(memory_order_seq_cst);
        uint64_t open = atomic_load(&g_sub_open);
        uint64_t fence = open ? open : atomic_load(&g_fence);
        @autoreleasepool { for (int i = 0; i < nold; i++) { defer_obj_at((__bridge id)old[i], 1, fence); CFRelease(old[i]); } }
    }
}"""
    text = _replace_once(text, old_samp, new_samp, "nvn_mtl.m mtl_reg_samp")

    # 6. mtl_warm_stop stops keeper on quit
    text = _replace_once(
        text,
        "void mtl_warm_stop(void) {\n    if (atomic_exchange(&g_warm_stop, 1)) return;",
        "void mtl_warm_stop(void) {\n    gpu_keep_quit();\n    if (atomic_exchange(&g_warm_stop, 1)) return;",
        "nvn_mtl.m mtl_warm_stop",
    )

    # 7. args_cbuf_only & state_bind_program (upstream 98852cc)
    text = _replace_once(
        text,
        "        case NVN_RB_SAMP: case NVN_RB_SAMPT: case NVN_RB_SAMPI: case NVN_RB_TEX: case NVN_RB_IMG: case NVN_RB_SBUFP: case NVN_RB_SUPPORT: case NVN_RB_C1:",
        "        case NVN_RB_SAMP: case NVN_RB_SAMPT: case NVN_RB_SAMPI: case NVN_RB_TEX: case NVN_RB_IMG: case NVN_RB_SBUFP: case NVN_RB_TEXP: case NVN_RB_SAMPP: case NVN_RB_IMGP: case NVN_RB_TEXQUERY: case NVN_RB_SUPPORT: case NVN_RB_C1:",
        "nvn_mtl.m args_cbuf_only",
    )
    text = _replace_once(
        text,
        "    if (__builtin_expect((bp_->stages & 0x20) && bp_->prog != S.cprog, 0)) { S.cprog = bp_->prog; args_dirty_all(); }\n"
        "    int gbits = gfx_stage_bits(bp_->stages);\n"
        "    if (__builtin_expect(gbits != 0, 1)) { const prog_t *np = bind_stages(bp_->prog, gbits); if (np != S.prog) { S.prog = np; PSO_DIRTY_PROG(); args_dirty_all(); } }",
        "    if (__builtin_expect((bp_->stages & 0x20) && bp_->prog != S.cprog, 0)) { S.cprog = bp_->prog; args_dirty(5); }\n"
        "    int gbits = gfx_stage_bits(bp_->stages);\n"
        "    if (__builtin_expect(gbits != 0, 1)) { const prog_t *np = bind_stages(bp_->prog, gbits); if (np != S.prog) { S.prog = np; PSO_DIRTY_PROG(); } }",
        "nvn_mtl.m state_bind_program",
    )

    # 8. pass_split_try (upstream c14e533)
    text = _replace_once(
        text,
        "    if (n <= 0 || !g_enc || g_stat_draw - g_cut_draw0 < (uint64_t)n || rx_inflight() > 0 || !sub_cut_ready()) return;",
        "    if (n <= 0 || !g_enc || g_stat_draw - g_cut_draw0 < (uint64_t)n || rx_work_pending() || !sub_cut_ready()) return;",
        "nvn_mtl.m pass_split_try",
    )

    # 9. present_now notes present period
    text = _replace_once(
        text,
        "    if (atomic_load(&g_gpu_lost) || atomic_load(&g_present_suspended)) return 0;\n    CAMetalLayer *layer",
        "    if (atomic_load(&g_gpu_lost) || atomic_load(&g_present_suspended)) return 0;\n    gpu_keep_note(period);\n    CAMetalLayer *layer",
        "nvn_mtl.m present_now gpu_keep_note",
    )

    # 10. mtl_set_present_suspended & mtl_present_discard wake keeper + insert implementation
    text = _replace_once(
        text,
        "void mtl_set_present_suspended(int on) { atomic_store(&g_present_suspended, on != 0); }",
        "void mtl_set_present_suspended(int on) { atomic_store(&g_present_suspended, on != 0); if (on) gpu_keep_wake(); }",
        "nvn_mtl.m mtl_set_present_suspended",
    )
    text = _replace_once(
        text,
        "void mtl_present_discard(int on) { atomic_store(&g_present_discard, on != 0); if (on) present_drop_for_suspend(); }",
        "void mtl_present_discard(int on) { atomic_store(&g_present_discard, on != 0); if (on) { present_drop_for_suspend(); gpu_keep_wake(); } }\n" + GPU_KEEP_IMPL,
        "nvn_mtl.m mtl_present_discard + GPU_KEEP_IMPL",
    )

    mtl_path.write_text(text, encoding="utf-8")
    print("[nvn-perf] Patched nvn_mtl.m (e227582 iOS+boost + c14e533 + 98852cc + 5478086)")


def patch_settings_tsv(settings_path: Path):
    text = settings_path.read_text(encoding="utf-8")
    anchor = "DM_FPS_HOLD\ttoggle\ton/off\tDM_GAME_FPS_HOLD\tDM_GAME_FPS_TARGET!=0\tPerformance\tHold frames when late"
    new_row = (
        anchor
        + "\nDM_GPU_KEEP\tchoice\ton=Reactive recovery (Recommended),boost=Always high clock (Experimental),off=Off\ton\tgfxapi:nvn\tPerformance\tGPU clock keeper\tPrevents Apple Silicon GPU downclocking from trapping the game at 30 fps."
    )
    text = _replace_once(text, anchor, new_row, "settings.tsv DM_GPU_KEEP")
    settings_path.write_text(text, encoding="utf-8")
    print("[nvn-perf] Patched dm/games/settings.tsv with DM_GPU_KEEP")


def apply_nvn_perf_patches(nxnative_dir: Path):
    nvn_dir = nxnative_dir / "dm" / "gfx" / "nvn"
    shutil.copy2(PERF_DIR / "nvn_fstep.h", nvn_dir / "nvn_fstep.h")
    shutil.copy2(PERF_DIR / "nvn_gpu_keep.h", nvn_dir / "nvn_gpu_keep.h")
    print("[nvn-perf] Installed nvn_fstep.h (606b8ed) and nvn_gpu_keep.h (e227582+boost)")
    patch_hle_nvn_c(nvn_dir / "hle_nvn.c")
    patch_nvn_rec_h(nvn_dir / "nvn_rec.h")
    patch_nvn_mtl_m(nvn_dir / "nvn_mtl.m")
    patch_settings_tsv(nxnative_dir / "dm" / "games" / "settings.tsv")
