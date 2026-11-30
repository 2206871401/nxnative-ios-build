#include "HookChainCore.h"
#include <assert.h>
#include <stdio.h>

enum { NATIVE=0x1000, SLOT=0x2000, COMBAT=0x3000, SLIDE=0x4000,
       CCELL=0x5000, SCELL=0x6000, UNKNOWN=0x7000 };
static FRChainView view(void) {
    return (FRChainView){.nativePost=NATIVE,.slotAddress=SLOT,.slotValue=NATIVE,
        .profilesVerified=true,.slotWritable=true,.combatPost=COMBAT,
        .combatCell=CCELL,.slidePost=SLIDE,.slideCell=SCELL,
        .combatCellWritable=true,.slideCellWritable=true};
}
static void expect(FRChainView v,FRChainState state,uintptr_t cell) {
    FRChainPlan p=FRPlanHookChain(v);assert(p.state==state);
    if(state==FR_CHAIN_READY) {
        assert(p.cell==cell && p.expected==NATIVE && p.original==NATIVE);
    } else assert(p.cell==0 && p.original==0 && p.expected==0);
}
int main(void) {
    FRChainView v=view();expect(v,FR_CHAIN_READY,SLOT);
    v.slotWritable=false;expect(v,FR_CHAIN_REFUSE,0);
    v=view();v.combatLoaded=true;expect(v,FR_CHAIN_WAIT,0);
    v.slotValue=COMBAT;expect(v,FR_CHAIN_WAIT,0);
    v.combatOriginal=NATIVE;expect(v,FR_CHAIN_READY,CCELL);
    v=view();v.slideLoaded=true;expect(v,FR_CHAIN_WAIT,0);
    v.slotValue=SLIDE;expect(v,FR_CHAIN_WAIT,0);
    v.slideOriginal=NATIVE;expect(v,FR_CHAIN_READY,SCELL);
    puts("PASS: standalone and each companion alone preserve the parent and append at the native tail");
    v=view();v.combatLoaded=v.slideLoaded=true;
    expect(v,FR_CHAIN_WAIT,0);
    v.slotValue=COMBAT;expect(v,FR_CHAIN_WAIT,0);
    v.combatOriginal=NATIVE;expect(v,FR_CHAIN_WAIT,0);
    v.combatOriginal=SLIDE;expect(v,FR_CHAIN_WAIT,0);
    v.slideOriginal=NATIVE;expect(v,FR_CHAIN_READY,SCELL);
    /* A read-only parent slot doesn't prevent extending a writable original
     * cell, because no write to the parent slot is needed in this case. */
    v.slotWritable=false;expect(v,FR_CHAIN_READY,SCELL);
    puts("PASS: three-library startup waits for combat then slide; only the slide original cell is selected");
    v.slideOriginal=UNKNOWN;expect(v,FR_CHAIN_REFUSE,0);
    v.slideOriginal=NATIVE;v.combatOriginal=UNKNOWN;expect(v,FR_CHAIN_REFUSE,0);
    v.combatOriginal=SLIDE;v.slotValue=UNKNOWN;expect(v,FR_CHAIN_REFUSE,0);
    v.slotValue=COMBAT;v.slideCellWritable=false;expect(v,FR_CHAIN_REFUSE,0);
    v.slideCellWritable=true;v.profilesVerified=false;expect(v,FR_CHAIN_REFUSE,0);
    puts("PASS: foreign callbacks, invalid fingerprints and read-only tail cells are refused without a write");
    return 0;
}
