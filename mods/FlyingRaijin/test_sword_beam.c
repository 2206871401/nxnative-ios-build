#include "SwordBeamCore.h"
#include "SwordBeamProfile.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>

static bool nearf(float a, float b, float eps) { return fabsf(a - b) <= eps; }

int main(void) {
    /* 1. Safe landing pullback + vertical lift geometry */
    FRVec3 safe = FRBeamSafePoint((FRVec3){0,10,0}, (FRVec3){39,11,0}, (FRVec3){40,11,0}, true);
    assert(nearf(safe.x, 40.0f - 1.35f, 0.02f));
    assert(nearf(safe.y, 11.0f - (1.0f/40.012f)*1.35f + 0.30f, 0.02f));
    assert(nearf(safe.z, 0.0f, 0.01f));

    /* Point-blank hit (1.0m): pullback clamped to 0.50m so Link never warps behind himself */
    FRVec3 pb = FRBeamSafePoint((FRVec3){0,0,0}, (FRVec3){0,0,0}, (FRVec3){1,0,0}, false);
    assert(nearf(pb.x, 0.50f, 0.01f) && nearf(pb.y, 0.30f, 0.01f));

    /* Straight downward shot from ledge -> lifts well above impact ground */
    FRVec3 down = FRBeamSafePoint((FRVec3){0,20,0}, (FRVec3){0,11,0}, (FRVec3){0,10,0}, true);
    assert(nearf(down.y, 10.0f + 1.35f + 0.30f, 0.01f));
    puts("PASS: FRBeamSafePoint pullback, point-blank clamp, and vertical clearance");

    /* 2. Scheme C (A): Mid-flight chase-warp consumes beam so later death does NOT overwrite retreat anchor */
    FRBeamState b = {0};
    const uint64_t MS = UINT64_C(1000000);
    FRVec3 p0 = {0,0,0}, fwd = {0,0,1};
    FRBeamUpdatePlayerContext(&b, 100*MS, 1, 1, FR_BUTTON_R, true, true, p0, fwd);
    FRBeamUpdatePlayerContext(&b, 200*MS, 2, 1, 0, true, true, p0, fwd);
    assert(FRBeamOnCalc(&b, 0x1000u, (FRVec3){0,1.2f,1.5f}, false, false, 210*MS) == FR_BEAM_CALC_STARTED);
    assert(b.active && !b.confirmed);
    FRBeamUpdatePlayerContext(&b, 220*MS, 3, 1, 0, true, true, p0, fwd);
    assert(FRBeamOnCalc(&b, 0x1000u, (FRVec3){0,1.2f,25.0f}, false, false, 230*MS) == FR_BEAM_CALC_UPDATED);
    assert(b.confirmed);
    /* Another unnamed actor nearby must NOT hijack an already-confirmed beam */
    assert(FRBeamOnCalc(&b, 0x1999u, (FRVec3){0,1.2f,1.0f}, false, false, 235*MS) == FR_BEAM_CALC_IGNORED);
    assert(b.beamId == 0x1000u);
    FRBeamAction act = FRBeamStepPlayer(&b, 240*MS, true, 0, true, false);
    assert(act.kind == FR_BEAM_ACT_CHASE_WARP && act.consumeL);
    assert(nearf(act.destination.z, 25.0f - 1.35f, 0.05f));
    assert(!b.active && b.ignoreBeamId == 0x1000u);
    /* Same beam continues ticking & later gets killed -> must be ignored! */
    FRBeamUpdatePlayerContext(&b, 260*MS, 4, 1, 0, true, true, act.destination, fwd);
    assert(FRBeamOnCalc(&b, 0x1000u, (FRVec3){0,1.2f,45.0f}, true, false, 265*MS) == FR_BEAM_CALC_IGNORED);
    act = FRBeamStepPlayer(&b, 280*MS, true, 0, false, false);
    assert(act.kind == FR_BEAM_ACT_NONE);
    /* After 2 ticks without ticking, ignore slot clears so reused heap pointer works next shot */
    FRBeamUpdatePlayerContext(&b, 300*MS, 5, 1, 0, true, true, p0, fwd);
    FRBeamUpdatePlayerContext(&b, 320*MS, 6, 1, FR_BUTTON_R, true, true, p0, fwd);
    assert(b.ignoreBeamId == 0);
    assert(FRBeamOnCalc(&b, 0x1000u, (FRVec3){0,1.2f,1.5f}, false, true, 330*MS) == FR_BEAM_CALC_STARTED);
    assert(b.confirmed && b.exactBeam);
    puts("PASS: mid-flight chase-warp consumes beam, resists hijacking, and allows heap reuse");

    /* 3. Scheme C (B): Beam hits wall/enemy (kill bit + (0,0,0) reset guard) -> auto anchor at safe landing spot */
    memset(&b, 0, sizeof b);
    FRBeamUpdatePlayerContext(&b, 100*MS, 1, 1, FR_BUTTON_R, true, true, p0, fwd);
    assert(FRBeamOnCalc(&b, 0x2000u, (FRVec3){0,1.2f,2.0f}, false, false, 150*MS) == FR_BEAM_CALC_STARTED);
    FRBeamUpdatePlayerContext(&b, 170*MS, 2, 1, 0, true, true, p0, fwd);
    assert(FRBeamOnCalc(&b, 0x2000u, (FRVec3){0,1.2f,95.0f}, false, false, 180*MS) == FR_BEAM_CALC_UPDATED);
    /* Kill frame resets position to (0,0,0) -> guard keeps 95.0f! */
    assert(FRBeamOnCalc(&b, 0x2000u, (FRVec3){0,0,0}, true, false, 195*MS) == FR_BEAM_CALC_ENDED);
    FRBeamUpdatePlayerContext(&b, 200*MS, 3, 1, 0, true, true, p0, fwd);
    act = FRBeamStepPlayer(&b, 200*MS, true, 0, false, false);
    assert(act.kind == FR_BEAM_ACT_SET_ANCHOR && !act.consumeL);
    assert(nearf(act.destination.z, 95.0f - 1.35f, 0.05f));
    puts("PASS: killed beam with (0,0,0) reset guard commits safe 95m landing anchor");

    /* 4. Stall detection (hits wall without immediate kill bit) + vanish detection (destroyed without calc) */
    memset(&b, 0, sizeof b);
    FRBeamUpdatePlayerContext(&b, 100*MS, 1, 1, FR_BUTTON_R, true, true, p0, fwd);
    assert(FRBeamOnCalc(&b, 0x3000u, (FRVec3){0,1.2f,1.0f}, false, false, 120*MS) == FR_BEAM_CALC_STARTED);
    assert(FRBeamOnCalc(&b, 0x3000u, (FRVec3){0,1.2f,30.0f}, false, false, 140*MS) == FR_BEAM_CALC_UPDATED);
    assert(FRBeamOnCalc(&b, 0x3000u, (FRVec3){0,1.2f,30.01f}, false, false, 160*MS) == FR_BEAM_CALC_UPDATED);
    assert(FRBeamOnCalc(&b, 0x3000u, (FRVec3){0,1.2f,30.01f}, false, false, 180*MS) == FR_BEAM_CALC_ENDED);
    FRBeamUpdatePlayerContext(&b, 190*MS, 2, 1, 0, true, true, p0, fwd);
    act = FRBeamStepPlayer(&b, 190*MS, true, 0, false, false);
    assert(act.kind == FR_BEAM_ACT_SET_ANCHOR && nearf(act.destination.z, 30.01f - 1.35f, 0.05f));

    /* Vanish without kill/stall */
    memset(&b, 0, sizeof b);
    FRBeamUpdatePlayerContext(&b, 100*MS, 1, 1, FR_BUTTON_R, true, true, p0, fwd);
    assert(FRBeamOnCalc(&b, 0x4000u, (FRVec3){0,1.2f,1.0f}, false, false, 120*MS) == FR_BEAM_CALC_STARTED);
    assert(FRBeamOnCalc(&b, 0x4000u, (FRVec3){0,1.2f,60.0f}, false, false, 140*MS) == FR_BEAM_CALC_UPDATED);
    FRBeamUpdatePlayerContext(&b, 160*MS, 2, 1, 0, true, true, p0, fwd);
    assert(FRBeamStepPlayer(&b, 160*MS, true, 0, false, false).kind == FR_BEAM_ACT_NONE);
    FRBeamUpdatePlayerContext(&b, 210*MS, 3, 1, 0, true, true, p0, fwd);
    act = FRBeamStepPlayer(&b, 210*MS, true, 0, false, false);
    assert(act.kind == FR_BEAM_ACT_SET_ANCHOR && nearf(act.destination.z, 60.0f - 1.35f, 0.05f));
    puts("PASS: stall-impact and vanish-despawn both commit safe landing anchors");

    /* 5. Throw-recovery L buffer (tap L while blockReason==5, beam lands, then recovery ends -> ANCHOR_AND_WARP) */
    memset(&b, 0, sizeof b);
    FRBeamUpdatePlayerContext(&b, 100*MS, 1, 1, FR_BUTTON_R, true, true, p0, fwd);
    assert(FRBeamOnCalc(&b, 0x5000u, (FRVec3){0,1.2f,1.5f}, false, false, 120*MS) == FR_BEAM_CALC_STARTED);
    FRBeamUpdatePlayerContext(&b, 140*MS, 2, 1, FR_BUTTON_L, true, true, p0, fwd);
    act = FRBeamStepPlayer(&b, 140*MS, false, 5u, true, false);
    assert(act.kind == FR_BEAM_ACT_NONE && act.consumeL && b.bufferedL);
    assert(FRBeamOnCalc(&b, 0x5000u, (FRVec3){0,1.2f,10.0f}, false, false, 150*MS) == FR_BEAM_CALC_UPDATED);
    assert(FRBeamOnCalc(&b, 0x5000u, (FRVec3){0,1.2f,12.0f}, true, false, 160*MS) == FR_BEAM_CALC_ENDED);
    /* Still in recovery on tick 3 -> holds buffered warp */
    FRBeamUpdatePlayerContext(&b, 170*MS, 3, 1, 0, true, true, p0, fwd);
    assert(FRBeamStepPlayer(&b, 170*MS, false, 5u, false, false).kind == FR_BEAM_ACT_NONE);
    /* Recovery ends on tick 4 -> executes ANCHOR_AND_WARP */
    FRBeamUpdatePlayerContext(&b, 190*MS, 4, 1, 0, true, true, p0, fwd);
    act = FRBeamStepPlayer(&b, 190*MS, true, 0, false, false);
    assert(act.kind == FR_BEAM_ACT_ANCHOR_AND_WARP && nearf(act.destination.z, 12.0f - 1.35f, 0.05f));
    puts("PASS: throw-recovery L buffer smoothly executes warp once recovery finishes");

    /* 6. Enemy beam / held-weapon / unselected rune / stale R rejection */
    memset(&b, 0, sizeof b);
    /* No R pressed -> ignored */
    FRBeamUpdatePlayerContext(&b, 100*MS, 1, 1, 0, true, true, p0, fwd);
    assert(FRBeamOnCalc(&b, 0x6000u, (FRVec3){0,1.2f,2.0f}, false, false, 120*MS) == FR_BEAM_CALC_IGNORED);
    /* Another rune selected -> ignored */
    FRBeamUpdatePlayerContext(&b, 200*MS, 2, 1, FR_BUTTON_R, true, false, p0, fwd);
    assert(FRBeamOnCalc(&b, 0x6001u, (FRVec3){0,1.2f,2.0f}, false, false, 220*MS) == FR_BEAM_CALC_IGNORED);
    /* Distant Guardian beam (20m away) even right after R -> ignored */
    FRBeamUpdatePlayerContext(&b, 300*MS, 3, 1, FR_BUTTON_R, true, true, p0, fwd);
    assert(FRBeamOnCalc(&b, 0x6002u, (FRVec3){0,1.2f,20.0f}, false, false, 320*MS) == FR_BEAM_CALC_IGNORED);
    /* Nearby enemy beam flying TOWARD Link -> rejected on inbound motion check */
    assert(FRBeamOnCalc(&b, 0x6003u, (FRVec3){0,1.2f,5.0f}, false, false, 330*MS) == FR_BEAM_CALC_STARTED);
    assert(FRBeamOnCalc(&b, 0x6003u, (FRVec3){0,1.2f,4.0f}, false, false, 345*MS) == FR_BEAM_CALC_REJECTED);
    assert(!b.active);
    /* Beam spawned behind Link's back -> rejected immediately */
    assert(FRBeamOnCalc(&b, 0x6004u, (FRVec3){0,1.2f,-3.0f}, false, false, 350*MS) == FR_BEAM_CALC_REJECTED);
    assert(!b.active);
    /* Held weapon walking WITH Link (< 2.0m from current playerPos) -> never confirms or marks */
    FRBeamUpdatePlayerContext(&b, 400*MS, 4, 1, FR_BUTTON_R, true, true, (FRVec3){0,0,0}, fwd);
    assert(FRBeamOnCalc(&b, 0x6005u, (FRVec3){0,1.0f,0.6f}, false, false, 410*MS) == FR_BEAM_CALC_STARTED);
    FRBeamUpdatePlayerContext(&b, 420*MS, 5, 1, FR_BUTTON_R, true, true, (FRVec3){0,0,1.5f}, fwd);
    assert(FRBeamOnCalc(&b, 0x6005u, (FRVec3){0,1.0f,2.1f}, false, false, 430*MS) == FR_BEAM_CALC_UPDATED);
    assert(!b.confirmed);
    assert(FRBeamOnCalc(&b, 0x6005u, (FRVec3){0,1.0f,2.1f}, true, false, 440*MS) == FR_BEAM_CALC_ENDED);
    act = FRBeamStepPlayer(&b, 450*MS, true, 0, false, false);
    assert(act.kind == FR_BEAM_ACT_NONE);
    puts("PASS: enemy beams and held weapons are cleanly rejected");

    /* 7. Direct PlayerBeam profile & 120m max beam within 150m radius sanity */
    assert(FR_PBEAM_VTABLE_RVA == 0x1bc3558u);
    assert(FR_PBEAM_CALC_RVA == 0xb93184u);
    assert(FR_PBEAM_VT_CALC_SLOT == 69u);
    assert(FR_RADIUS == 150.0f);
    assert(FRInside((FRVec3){0,0,0}, (FRVec3){0,0,120.0f}));
    assert(!FRInside((FRVec3){0,0,0}, (FRVec3){0,0,151.0f}));
    puts("PASS: SwordBeamProfile direct vtable 0x1bc3558/0xb93184 and 150m radius verified");
    return 0;
}
