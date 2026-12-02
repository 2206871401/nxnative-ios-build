#include <assert.h>
#include <stdio.h>
#include "AirTcrCore.h"

int main(void) {
    BRAirTcr t={0};
    void *actor=(void *)0x1000;
    uintptr_t unit=0x2000;
    uint32_t id=7;
    uint64_t now=UINT64_C(1000000000);
    const uint64_t BTN_B=UINT64_C(0x2);

    // Ground ZR+Y must never arm Air TCR.
    assert(brAirTcrStep(&t,actor,0,now,true,BR_SURFACE_GROUND,true,unit,id,true)==BR_AIR_TCR_NONE);
    now+=16000000;
    assert(brAirTcrStep(&t,actor,BR_TCR_ZR|BR_TCR_Y,now,true,BR_SURFACE_GROUND,true,unit,id,true)==BR_AIR_TCR_NONE);
    assert(!t.armed);

    // Midair ZR alone (bow) or Y alone (jump slash) must never arm.
    now+=16000000;
    assert(brAirTcrStep(&t,actor,0,now,true,BR_SURFACE_AIR,true,unit,id,true)==BR_AIR_TCR_NONE);
    now+=16000000;
    assert(brAirTcrStep(&t,actor,BR_TCR_ZR,now,true,BR_SURFACE_OTHER,true,unit,id,true)==BR_AIR_TCR_NONE);
    now+=300000000; // > 150ms later, release ZR and press Y alone
    assert(brAirTcrStep(&t,actor,BR_TCR_Y,now,true,BR_SURFACE_AIR,true,unit,id,true)==BR_AIR_TCR_NONE);
    assert(!t.armed);

    // Midair simultaneous ZR+Y with stored mark arms, survives midair B (bow cancel)
    // and midair OTHER states (bow bullet time), and fires immediately on landing.
    now+=16000000;
    assert(brAirTcrStep(&t,actor,0,now,true,BR_SURFACE_AIR,true,unit,id,true)==BR_AIR_TCR_NONE);
    now+=16000000;
    assert(brAirTcrStep(&t,actor,BR_TCR_ZR|BR_TCR_Y,now,true,BR_SURFACE_AIR,true,unit,id,true)==BR_AIR_TCR_ARM);
    assert(t.armed);
    now+=50000000;
    assert(brAirTcrStep(&t,actor,BTN_B,now,true,BR_SURFACE_OTHER,true,unit,id,true)==BR_AIR_TCR_NONE);
    assert(t.armed);
    now+=100000000;
    assert(brAirTcrStep(&t,actor,0,now,true,BR_SURFACE_GROUND,true,unit,id,true)==BR_AIR_TCR_FIRE);
    assert(!t.armed);

    // Slightly staggered midair ZR then Y (within 150ms, e.g. touch screen) also arms
    // and waits through brief non-rushable landing frames before firing inside 300ms grace.
    now+=50000000;
    assert(brAirTcrStep(&t,actor,0,now,true,BR_SURFACE_AIR,true,unit,id,true)==BR_AIR_TCR_NONE);
    now+=16000000;
    assert(brAirTcrStep(&t,actor,BR_TCR_ZR,now,true,BR_SURFACE_OTHER,true,unit,id,true)==BR_AIR_TCR_NONE);
    now+=80000000; // 80ms later press Y
    assert(brAirTcrStep(&t,actor,BR_TCR_Y,now,true,BR_SURFACE_OTHER,true,unit,id,true)==BR_AIR_TCR_ARM);
    assert(t.armed);
    now+=100000000;
    assert(brAirTcrStep(&t,actor,0,now,true,BR_SURFACE_GROUND,true,unit,id,false)==BR_AIR_TCR_NONE);
    assert(t.armed && t.landed);
    now+=50000000;
    assert(brAirTcrStep(&t,actor,0,now,true,BR_SURFACE_GROUND,true,unit,id,true)==BR_AIR_TCR_FIRE);
    assert(!t.armed);

    // Lost target or timeout disarms cleanly without firing.
    now+=50000000;
    assert(brAirTcrStep(&t,actor,0,now,true,BR_SURFACE_AIR,true,unit,id,true)==BR_AIR_TCR_NONE);
    now+=16000000;
    assert(brAirTcrStep(&t,actor,BR_TCR_ZR|BR_TCR_Y,now,true,BR_SURFACE_AIR,true,unit,id,true)==BR_AIR_TCR_ARM);
    now+=16000000;
    assert(brAirTcrStep(&t,actor,0,now,true,BR_SURFACE_AIR,false,0,0,true)==BR_AIR_TCR_NONE);
    assert(!t.armed);

    puts("PASS: midair ZR+Y arms TCR (simultaneous or <=150ms staggered), survives bow bullet-time/B cancel, fires immediately on landing, and ignores ground/single-button/invalid-target states");
    return 0;
}
