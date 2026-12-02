// Platform-independent state machine for midair ZR+Y -> landing TCR trigger.
// Arms when both ZR and Y are pressed while airborne with a stored mark,
// survives midair B (bow cancel), and triggers the lightning rush on landing.
#ifndef BOTW_AIR_TCR_CORE_H
#define BOTW_AIR_TCR_CORE_H
#include <stdint.h>
#include <stdbool.h>
#include <string.h>

#define BR_TCR_Y UINT64_C(0x8)
#define BR_TCR_ZR UINT64_C(0x200)
#define BR_TCR_CHORD (BR_TCR_ZR|BR_TCR_Y)
#define BR_TCR_SYNC_WINDOW_NS UINT64_C(150000000)
#define BR_AIR_TCR_TIMEOUT_NS UINT64_C(6000000000)
#define BR_AIR_TCR_LAND_GRACE_NS UINT64_C(300000000)

enum {
    BR_SURFACE_OTHER=0,
    BR_SURFACE_GROUND=1,
    BR_SURFACE_AIR=2
};
enum {
    BR_AIR_TCR_NONE=0,
    BR_AIR_TCR_ARM=1,
    BR_AIR_TCR_FIRE=2
};

typedef struct {
    void *actor;
    uint64_t previous,zrEdgeAt,yEdgeAt,deadline,landedAt;
    uintptr_t markUnit;
    uint32_t markId;
    bool initialized,inAir,armed,landed,latched;
} BRAirTcr;

static void brAirTcrReset(BRAirTcr *t,void *actor,uint64_t buttons) {
    memset(t,0,sizeof *t);
    t->actor=actor;t->previous=buttons;t->initialized=true;
    t->latched=(buttons&BR_TCR_CHORD)==BR_TCR_CHORD;
}
static void brAirTcrDisarm(BRAirTcr *t) {
    t->armed=false;t->landed=false;t->deadline=0;t->landedAt=0;
}
static unsigned brAirTcrStep(BRAirTcr *t,void *actor,uint64_t buttons,uint64_t now,
                             bool inputFresh,unsigned surface,bool hasTarget,
                             uintptr_t markUnit,uint32_t markId,bool canRush) {
    if(!t->initialized || t->actor!=actor) {
        brAirTcrReset(t,actor,buttons);
        if(surface==BR_SURFACE_AIR)t->inAir=true;
        return BR_AIR_TCR_NONE;
    }
    uint64_t rising=buttons & ~t->previous;
    bool chord=(buttons&BR_TCR_CHORD)==BR_TCR_CHORD;
    bool chordEdge=chord && (t->previous&BR_TCR_CHORD)!=BR_TCR_CHORD;
    t->previous=buttons;
    if(!chord)t->latched=false;
    if(!inputFresh) {
        brAirTcrDisarm(t);t->latched=true;return BR_AIR_TCR_NONE;
    }
    if(surface==BR_SURFACE_AIR) {
        t->inAir=true;t->landed=false;
    } else if(surface==BR_SURFACE_GROUND) {
        if(t->inAir && t->armed && !t->landed) {
            t->landed=true;t->landedAt=now;
        }
        t->inAir=false;
    }
    // Check expiration or invalid/changed target while armed.
    if(t->armed) {
        if(!hasTarget || markUnit!=t->markUnit || markId!=t->markId
           || now>=t->deadline
           || (t->landed && now>=t->landedAt && now-t->landedAt>BR_AIR_TCR_LAND_GRACE_NS)) {
            brAirTcrDisarm(t);
            return BR_AIR_TCR_NONE;
        }
        if(surface==BR_SURFACE_GROUND && canRush) {
            brAirTcrDisarm(t);
            return BR_AIR_TCR_FIRE;
        }
        return BR_AIR_TCR_NONE;
    }
    // Only arm while airborne (including midair bow bullet-time where surface==OTHER
    // after launching from AIR) and a valid stored combat mark is present.
    if(!t->inAir) {
        t->zrEdgeAt=0;t->yEdgeAt=0;return BR_AIR_TCR_NONE;
    }
    if(rising&BR_TCR_ZR)t->zrEdgeAt=now;
    if(rising&BR_TCR_Y)t->yEdgeAt=now;
    bool syncPair=t->zrEdgeAt && t->yEdgeAt
        && ((t->zrEdgeAt>=t->yEdgeAt && t->zrEdgeAt-t->yEdgeAt<=BR_TCR_SYNC_WINDOW_NS)
            || (t->yEdgeAt>=t->zrEdgeAt && t->yEdgeAt-t->zrEdgeAt<=BR_TCR_SYNC_WINDOW_NS));
    bool trigger=(chordEdge && !t->latched) || ((rising&BR_TCR_CHORD) && syncPair);
    if(trigger && hasTarget) {
        t->armed=true;t->landed=false;t->markUnit=markUnit;t->markId=markId;
        t->deadline=now+BR_AIR_TCR_TIMEOUT_NS;
        t->zrEdgeAt=0;t->yEdgeAt=0;
        if(chord)t->latched=true;
        return BR_AIR_TCR_ARM;
    }
    return BR_AIR_TCR_NONE;
}
#endif
