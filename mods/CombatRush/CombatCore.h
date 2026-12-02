// Platform-independent input edges and lifetime rules. No fabricated input.
#ifndef BOTW_COMBAT_CORE_H
#define BOTW_COMBAT_CORE_H
#include <stdint.h>
#include <stdbool.h>
#include <string.h>

#define BR_Y UINT64_C(0x8)
#define BR_B UINT64_C(0x2)
#define BR_ZL UINT64_C(0x100)
#define BR_CHORD (BR_ZL|BR_Y|BR_B)
#define BR_TIMEOUT_NS UINT64_C(5000000000)

typedef struct { uintptr_t unit; uint32_t id; } BRMark;
typedef struct {
    void *actor;
    uint64_t previous, deadline;
    BRMark mark;
    bool initialized, armed, ownsSlow, hadMark, awaitRelease, slowFinished;
} BRCore;
typedef struct {
    bool (*target)(void *, BRMark *);
    bool (*canRush)(void *);
    bool (*beginSlow)(void *); // true when this request owns a newly started timer
    bool (*slowAlive)(void *);
    void (*clearSlow)(void *);
    unsigned (*rush)(void *,const BRMark *);
    void (*event)(unsigned);
} BROps;
enum { BR_ARM=1, BR_RUSH, BR_NO_TARGET, BR_NO_GRAPH, BR_CANCEL,
       BR_EXPIRED, BR_TARGET_CHANGED, BR_ENGINE_ENDED, BR_RUSH_FAILED, BR_LEAVE,
       BR_LINK_SEEN, BR_LINK_LOST, BR_TARGET_TRANSFER, BR_READY_ENTER,
       BR_READY_EXIT, BR_MARK_CACHED, BR_MARK_RESTORED, BR_CACHE_INVALID,
       BR_SLOW_FINISHED, BR_RANGE_SET, BR_RANGE_UNAVAILABLE, BR_RUSH_ENDED,
       BR_BLINK_APPLIED, BR_BLINK_REFUSED, BR_BLINK_OBSERVED, BR_REQUEST_QUEUED,
       BR_STRIKE_REQUESTED, BR_STRIKE_UNAVAILABLE, BR_MANUAL_SLOW_EXIT,
       BR_AIR_TCR_ARMED, BR_AIR_TCR_LAND_RUSH };
enum { BR_REQUEST_FAILED=0, BR_REQUEST_EXECUTED=1, BR_REQUEST_PENDING=2 };

static void brCancel(BRCore *c, const BROps *op, void *context, unsigned reason) {
    if (!c->armed) return;
    if (c->ownsSlow) op->clearSlow(context);
    c->armed=false; c->ownsSlow=false;
    op->event(reason);
}

// Return true only when the native normal-state calculation is replaced for
// this frame by a complete native state request, as that calculation itself does.
static bool brStep(BRCore *c,const BROps *op,void *context,void *actor,
                   uint64_t buttons,uint64_t now,bool inputFresh) {
    if (c->actor!=actor || !c->initialized) {
        memset(c,0,sizeof *c); c->actor=actor;c->initialized=true;
        c->previous=buttons;return false;
    }
    uint64_t rising=buttons & ~c->previous;
    bool chord=(buttons&BR_CHORD)==BR_CHORD;
    bool chordEdge=chord && (c->previous&BR_CHORD)!=BR_CHORD;
    c->previous=buttons;
    if (!inputFresh) {brCancel(c,op,context,BR_CANCEL);return false;}
    if (c->armed) {
        // Activation is a chord; a stored rush is independent of ZL focus.
        if (!c->awaitRelease && (rising&BR_B) && !chord) {
            brCancel(c,op,context,BR_CANCEL);return false;
        }
        BRMark mark={0};bool valid=op->target(context,&mark);
        if(c->hadMark && (!valid || mark.unit!=c->mark.unit || mark.id!=c->mark.id)) {
            brCancel(c,op,context,BR_TARGET_CHANGED);return false;
        }
        if(valid && !c->hadMark){c->mark=mark;c->hadMark=true;}
        bool expired=now>=c->deadline;
        if(!c->slowFinished && (expired || !op->slowAlive(context))) {
            // End visual/time effects, retain only valid native rush readiness.
            // This never restarts slow motion or writes a new timer.
            c->slowFinished=true;
            if(c->ownsSlow)op->clearSlow(context);
            c->ownsSlow=false;
            if(!c->hadMark) {
                brCancel(c,op,context,expired?BR_EXPIRED:BR_ENGINE_ENDED);return false;
            }
            op->event(BR_SLOW_FINISHED);
        }
        // Both Y and B participate in activation. Do not turn that Y into a
        // rush or that B into a cancellation. Require their release first.
        if(c->awaitRelease) {
            if(!(buttons&(BR_Y|BR_B)))c->awaitRelease=false;
            return false;
        }
        if(chord){c->awaitRelease=true;return false;}
        if (rising&BR_Y) {
            // A rush target is a prerequisite for the rush, not for slow motion.
            // No substitute target is acquired from ZL attention.
            if (!valid) {op->event(BR_NO_TARGET);return false;}
            if (!op->canRush(context)) {op->event(BR_NO_GRAPH);return false;}
            unsigned result=op->rush(context,&mark);
            if (result==BR_REQUEST_EXECUTED || result==BR_REQUEST_PENDING) {
                c->armed=false;c->ownsSlow=false; // native rush owns its own timer/cleanup
                op->event(result==BR_REQUEST_PENDING?BR_REQUEST_QUEUED:BR_RUSH);return true;
            }
            brCancel(c,op,context,BR_RUSH_FAILED);return false;
        }
        return false;
    }
    if (chordEdge) {
        // Snapshot a target if one is currently recognized, without blocking the
        // independent slow request. An unreadable/absent target is diagnosed on Y.
        c->hadMark=op->target(context,&c->mark);
        c->slowFinished=false;
        c->ownsSlow=op->beginSlow(context);
        if (!op->slowAlive(context)) {
            if(c->ownsSlow)op->clearSlow(context);
            c->ownsSlow=false;op->event(BR_ENGINE_ENDED);return false;
        }
        c->armed=true;c->awaitRelease=true;c->deadline=now+BR_TIMEOUT_NS;op->event(BR_ARM);
        return true;
    }
    return false;
}
#endif
