#ifndef FLYING_RAIJIN_CORE_H
#define FLYING_RAIJIN_CORE_H
/* Game-thread state machine. Engine integration and rune selection are separate.
 * A queue request alone MUST NOT be acknowledged as a successful teleport.
 */
#include <stdbool.h>
#include <stdint.h>
#include <math.h>
#include <string.h>

#define FR_RADIUS 200.0f
#define FR_LIFETIME_NS UINT64_C(60000000000)
#define FR_PENDING_NS UINT64_C(1000000000)
#define FR_MAX_PENDING_TICKS 8u
#define FR_BUTTON_L (UINT64_C(1) << 6)
#define FR_CONFIRM_DISTANCE 0.50f

typedef struct { float x,y,z; } FRVec3;
typedef enum { FR_NONE, FR_PLACE, FR_QUEUE_WARP, FR_SWAP_CONFIRMED } FRCommand;
typedef enum {
    FR_REASON_NONE, FR_REASON_TIME, FR_REASON_DISTANCE, FR_REASON_SESSION,
    FR_REASON_DISABLED, FR_REASON_BAD_POSITION, FR_REASON_CLOCK,
    FR_REASON_WARP_TIMEOUT, FR_REASON_WARP_REJECTED
} FRReason;
typedef struct {
    uint64_t now, session, held;
    FRVec3 position;
    bool allowed, selected;
    /* Engine readback must confirm the transform AND controller/rigid-body
     * synchronization for the matching transaction ticket. */
    bool warpFailed, syncConfirmed;
    uint64_t syncTicket;
} FRFrame;
typedef struct {
    FRCommand command;
    FRReason reason;
    bool anchorCleared, cancelOwnedWarp;
    uint64_t ticket;
    FRVec3 destination, oldPosition;
} FRResult;
typedef struct {
    bool initialized, lastDown, hasAnchor, pending, placing;
    uint64_t session, lastNow, created, requestTime, ticket;
    unsigned pendingTicks;
    FRVec3 anchor, oldPosition, destination;
} FRCore;

static inline bool FRFinite(FRVec3 p) {
    return isfinite(p.x) && isfinite(p.y) && isfinite(p.z);
}
static inline double FRDistance2(FRVec3 a, FRVec3 b) {
    double x=(double)a.x-b.x,y=(double)a.y-b.y,z=(double)a.z-b.z;
    return x*x+y*y+z*z;
}
static inline bool FRInside(FRVec3 a,FRVec3 b) {
    return FRFinite(a) && FRFinite(b) &&
           FRDistance2(a,b)<=(double)FR_RADIUS*(double)FR_RADIUS;
}
/* Keep horizontal facing, discard wall/glider roll and pitch. Native Fall
 * cleanup and the synchronized warp still own the actual physics changes. */
static inline bool FRUprightTransform(float out[12],const float in[12],FRVec3 p) {
    if(!FRFinite(p))return false;
    for(unsigned i=0;i<12;i++)if(!isfinite(in[i]))return false;
    double x=in[2],z=in[10],n=sqrt(x*x+z*z);
    if(n<0.00001){x=-(double)in[8];z=in[0];n=sqrt(x*x+z*z);}
    if(n<0.00001)return false;
    float fx=(float)(x/n),fz=(float)(z/n);
    const float m[12]={fz,0,fx,p.x,0,1,0,p.y,-fx,0,fz,p.z};
    memcpy(out,m,sizeof m);return true;
}
static inline void FRInvalidate(FRCore *s,FRResult *r,FRReason why) {
    r->anchorCleared=s->hasAnchor || s->placing;
    r->cancelOwnedWarp=s->pending;
    r->ticket=s->ticket;r->reason=why;
    s->hasAnchor=s->pending=s->placing=false;s->pendingTicks=0;
}
/* Commit a validated coordinate independently of optional visual resources.
 * Missing/unloaded art must not disable the movement skill. */
static inline bool FRAcknowledgePlacement(FRCore *s,uint64_t ticket,
                                          uint64_t now,bool positionAccepted) {
    if(!s->placing || s->ticket!=ticket)return false;
    s->placing=false;
    if(!positionAccepted || !FRFinite(s->destination) ||
       now<s->requestTime || now-s->requestTime>=FR_PENDING_NS)
        return false;
    s->hasAnchor=true;s->anchor=s->destination;s->created=now;return true;
}
/* Commit a validated external anchor (e.g. sword beam impact point) with fresh TTL. */
static inline bool FRSetAnchor(FRCore *s,uint64_t now,FRVec3 anchor) {
    if(!s->initialized || s->pending || s->placing || !FRFinite(anchor))return false;
    s->hasAnchor=true;s->anchor=anchor;s->created=now;return true;
}
/* Queue a direct warp to an external target (e.g. live sword beam). Upon warp
 * confirmation, FRUpdate commits oldPosition as the new retreat anchor. */
static inline FRResult FRRequestWarpTo(FRCore *s,uint64_t now,FRVec3 from,FRVec3 to) {
    FRResult r;memset(&r,0,sizeof r);
    if(!s->initialized || s->pending || s->placing || !FRInside(from,to))return r;
    if(++s->ticket==0)++s->ticket;
    s->pending=true;s->pendingTicks=0;s->requestTime=now;
    s->oldPosition=from;s->destination=to;
    r.command=FR_QUEUE_WARP;r.ticket=s->ticket;
    r.destination=to;r.oldPosition=from;
    return r;
}
/* A native queue rejection leaves the original valid anchor in place. */
static inline bool FRRejectQueue(FRCore *s,uint64_t ticket) {
    if(!s->pending || s->ticket!=ticket)return false;
    s->pending=false;s->pendingTicks=0;return true;
}
static inline FRResult FRUpdate(FRCore *s,FRFrame f) {
    FRResult r;memset(&r,0,sizeof r);
    bool down=(f.held&FR_BUTTON_L)!=0;
    if(!s->initialized) {
        s->initialized=true;s->session=f.session;s->lastNow=f.now;
        s->lastDown=down;return r;
    }
    bool edge=down && !s->lastDown;s->lastDown=down;
    if(f.session!=s->session || f.session==0) {
        FRInvalidate(s,&r,FR_REASON_SESSION);s->session=f.session;
        s->lastNow=f.now;return r;
    }
    if(f.now<s->lastNow) {
        FRInvalidate(s,&r,FR_REASON_CLOCK);s->lastNow=f.now;return r;
    }
    s->lastNow=f.now;
    if(!FRFinite(f.position)) {
        FRInvalidate(s,&r,FR_REASON_BAD_POSITION);return r;
    }
    if(s->hasAnchor) {
        if(f.now-s->created>=FR_LIFETIME_NS)FRInvalidate(s,&r,FR_REASON_TIME);
        else if(!FRInside(f.position,s->anchor))FRInvalidate(s,&r,FR_REASON_DISTANCE);
    }
    if(!f.allowed) {
        if(s->pending || s->placing) {
            r.cancelOwnedWarp=s->pending;r.ticket=s->ticket;
            r.reason=FR_REASON_DISABLED;s->pending=s->placing=false;
        }
        return r; /* The held edge has already been consumed locally. */
    }
    if(s->placing) {
        if(f.now-s->requestTime>=FR_PENDING_NS)
            FRInvalidate(s,&r,FR_REASON_WARP_TIMEOUT);
        return r;
    }
    if(s->pending) {
        if(f.warpFailed && f.syncTicket==s->ticket) {
            r.reason=FR_REASON_WARP_REJECTED;r.ticket=s->ticket;
            s->pending=false;s->pendingTicks=0;return r;
        }
        if(f.syncConfirmed && f.syncTicket==s->ticket &&
           FRDistance2(f.position,s->destination)<=
                (double)FR_CONFIRM_DISTANCE*FR_CONFIRM_DISTANCE) {
            r.command=FR_SWAP_CONFIRMED;r.ticket=s->ticket;
            r.destination=s->oldPosition;r.oldPosition=s->destination;
            s->hasAnchor=true;s->anchor=s->oldPosition;s->created=f.now;
            s->pending=false;s->pendingTicks=0;return r;
        }
        if(++s->pendingTicks>=FR_MAX_PENDING_TICKS ||
           f.now-s->requestTime>=FR_PENDING_NS) {
            r.reason=FR_REASON_WARP_TIMEOUT;r.cancelOwnedWarp=true;
            r.ticket=s->ticket;s->pending=false;s->pendingTicks=0;
        }
        return r;
    }
    if(!f.selected || !edge)return r;
    /* No input injection: this is only a passive fresh-L observer. */
    if(++s->ticket==0)++s->ticket;
    s->requestTime=f.now;r.ticket=s->ticket;
    if(!s->hasAnchor) {
        s->placing=true;s->destination=f.position;
        r.command=FR_PLACE;r.destination=f.position;
    } else {
        s->pending=true;s->pendingTicks=0;s->oldPosition=f.position;
        s->destination=s->anchor;r.command=FR_QUEUE_WARP;
        r.destination=s->anchor;r.oldPosition=f.position;
    }
    return r;
}
#endif
