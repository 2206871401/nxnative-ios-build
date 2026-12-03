#ifndef FR_SWORD_BEAM_CORE_H
#define FR_SWORD_BEAM_CORE_H
/* Pure-C Master Sword Beam tracker & safe landing planner (Scheme C):
 *   - While a player-launched sword beam is in flight, fresh L chase-warps Link
 *     to the beam's safe position and leaves Link's departure point as the
 *     retreat anchor (the beam is then marked consumed so its later death does
 *     not overwrite the retreat anchor).
 *   - If the beam ends (impact/stop/kill/vanish) without being chase-warped,
 *     its safe landing point automatically becomes the Flying Raijin anchor
 *     (60s TTL, blue flame visual).
 *   - Never dereferences beam pointers outside Beam::calc; stores only opaque
 *     uintptr_t IDs and value snapshots.
 */
#include "FlyingRaijinCore.h"

#define FR_BUTTON_R             (UINT64_C(1) << 7)
#define FR_BEAM_R_WINDOW_NS     UINT64_C(1500000000) /* 1.5s after last R held */
#define FR_BEAM_SPAWN_MAX_DIST  6.5f
#define FR_BEAM_PULLBACK_MAX    1.35f  /* 1.0..1.5m safe standoff from wall/enemy */
#define FR_BEAM_LIFT_Y          0.30f  /* +0.30m floor/slope clearance */
#define FR_BEAM_STOP_DIST       0.05f
#define FR_BEAM_MIN_TRAVEL_STOP 0.40f
#define FR_BEAM_CONFIRM_TRAVEL  0.35f
#define FR_BEAM_MIN_PLAYER_SEP  2.0f   /* unnamed candidates must fly away from Link */
#define FR_BEAM_KILL_JUMP_MAX   10.0f  /* ignore (0,0,0) reset on kill frame */
#define FR_BEAM_VANISH_TICKS    2u
#define FR_BEAM_VANISH_NS       UINT64_C(60000000)   /* 60ms */
#define FR_BEAM_L_BUFFER_NS     UINT64_C(350000000)  /* 350ms throw-recovery buffer */

typedef enum {
    FR_BEAM_CALC_IGNORED = 0,
    FR_BEAM_CALC_STARTED,
    FR_BEAM_CALC_UPDATED,
    FR_BEAM_CALC_ENDED,
    FR_BEAM_CALC_REJECTED
} FRBeamCalcEvent;

typedef enum {
    FR_BEAM_ACT_NONE = 0,
    FR_BEAM_ACT_CHASE_WARP,
    FR_BEAM_ACT_SET_ANCHOR,
    FR_BEAM_ACT_ANCHOR_AND_WARP
} FRBeamActionKind;

typedef struct {
    FRBeamActionKind kind;
    FRVec3 destination;
    bool consumeL;
} FRBeamAction;

typedef struct {
    /* Player context snapshot updated by frPost. */
    bool contextOk, runeSelected;
    uint64_t session, tickSeq, lastRHeldNs;
    FRVec3 playerPos, playerFwd;

    /* Active beam tracking (value-only snapshot). */
    bool active, confirmed, exactBeam, consumed, ended;
    uintptr_t beamId, ignoreBeamId;
    uint64_t beamSession, spawnNs, lastSeenNs, lastTickSeq, ignoreLastTickSeq;
    FRVec3 launchPlayerPos, firstBeamPos, prevBeamPos, lastBeamPos, endSafePos;
    float maxTravel;
    unsigned stallFrames;

    /* Brief L buffer when tapped during throw-recovery while a beam is flying. */
    bool bufferedL;
    uint64_t bufferedLNs;
} FRBeamState;

static inline FRVec3 FRBeamSafePoint(FRVec3 launchPos, FRVec3 prevPos,
                                     FRVec3 beamPos, bool hasMoveDir) {
    if(!FRFinite(beamPos))return beamPos;
    double ux=0.0, uy=0.0, uz=0.0, travel=0.0;
    if(FRFinite(launchPos)) {
        double dx=(double)beamPos.x-launchPos.x;
        double dy=(double)beamPos.y-launchPos.y;
        double dz=(double)beamPos.z-launchPos.z;
        travel=sqrt(dx*dx+dy*dy+dz*dz);
        if(travel>0.05) { ux=dx/travel; uy=dy/travel; uz=dz/travel; }
    }
    if(travel<=0.05 && hasMoveDir && FRFinite(prevPos)) {
        double mx=(double)beamPos.x-prevPos.x;
        double my=(double)beamPos.y-prevPos.y;
        double mz=(double)beamPos.z-prevPos.z;
        double mn=sqrt(mx*mx+my*my+mz*mz);
        if(mn>0.001) { ux=mx/mn; uy=my/mn; uz=mz/mn; travel=mn; }
    }
    double pullback=travel*0.5;
    if(pullback>(double)FR_BEAM_PULLBACK_MAX)pullback=(double)FR_BEAM_PULLBACK_MAX;
    return (FRVec3){
        (float)((double)beamPos.x-ux*pullback),
        (float)((double)beamPos.y-uy*pullback+(double)FR_BEAM_LIFT_Y),
        (float)((double)beamPos.z-uz*pullback)
    };
}

static inline void FRBeamResetActive(FRBeamState *b) {
    b->active=b->confirmed=b->exactBeam=b->consumed=b->ended=false;
    b->beamId=0;b->maxTravel=0.0f;b->stallFrames=0;
    b->bufferedL=false;b->bufferedLNs=0;
}

static inline void FRBeamResetSession(FRBeamState *b, uint64_t session) {
    FRBeamResetActive(b);
    b->ignoreBeamId=0;b->ignoreLastTickSeq=0;
    b->lastRHeldNs=0;b->session=session;
}

static inline void FRBeamUpdatePlayerContext(FRBeamState *b, uint64_t now,
                                             uint64_t tickSeq, uint64_t session,
                                             uint64_t held, bool contextOk,
                                             bool runeSelected, FRVec3 playerPos,
                                             FRVec3 playerFwd) {
    if(session!=b->session || session==0) FRBeamResetSession(b, session);
    b->tickSeq=tickSeq;
    b->contextOk=contextOk;
    b->runeSelected=runeSelected;
    if(FRFinite(playerPos)) b->playerPos=playerPos;
    if(FRFinite(playerFwd)) b->playerFwd=playerFwd;
    if(contextOk && (held & FR_BUTTON_R)!=0) b->lastRHeldNs=now;
    /* Clear ignore slot once the finished/rejected beam stops ticking so a
     * future beam reusing the same heap address is accepted cleanly. */
    if(b->ignoreBeamId && contextOk &&
       tickSeq >= b->ignoreLastTickSeq + FR_BEAM_VANISH_TICKS) {
        b->ignoreBeamId=0;
    }
}

static inline FRBeamCalcEvent FRBeamOnCalc(FRBeamState *b, uintptr_t beamId,
                                           FRVec3 beamPos, bool killed,
                                           bool exactBeam, uint64_t now) {
    if(!beamId || !FRFinite(beamPos))return FR_BEAM_CALC_IGNORED;
    if(beamId==b->ignoreBeamId) {
        b->ignoreLastTickSeq=b->tickSeq;
        return FR_BEAM_CALC_IGNORED;
    }
    if(b->active && b->beamId==beamId) {
        if(exactBeam) { b->exactBeam=true; b->confirmed=true; }
        b->lastSeenNs=now;
        b->lastTickSeq=b->tickSeq;
        if(killed) {
            bool zeroReset=fabsf(beamPos.x)<0.001f && fabsf(beamPos.y)<0.001f &&
                           fabsf(beamPos.z)<0.001f &&
                           FRDistance2(b->lastBeamPos,(FRVec3){0,0,0})>1.0;
            if(!zeroReset &&
               FRDistance2(beamPos, b->lastBeamPos) <=
                   (double)FR_BEAM_KILL_JUMP_MAX * FR_BEAM_KILL_JUMP_MAX) {
                b->prevBeamPos=b->lastBeamPos;
                b->lastBeamPos=beamPos;
            }
            b->ended=true;
            b->endSafePos=FRBeamSafePoint(b->launchPlayerPos, b->prevBeamPos,
                                          b->lastBeamPos, b->maxTravel>0.05f);
            b->ignoreBeamId=beamId;
            b->ignoreLastTickSeq=b->tickSeq;
            return FR_BEAM_CALC_ENDED;
        }
        double step2=FRDistance2(beamPos, b->lastBeamPos);
        double tr=sqrt(FRDistance2(beamPos, b->firstBeamPos));
        b->prevBeamPos=b->lastBeamPos;
        b->lastBeamPos=beamPos;
        if((float)tr > b->maxTravel) b->maxTravel=(float)tr;

        /* Reject any non-player beam that spawns nearby but flies TOWARD Link.
         * Unnamed candidates must also move >= FR_BEAM_MIN_PLAYER_SEP away from
         * Link's CURRENT position so held weapons are never confirmed. */
        if(!b->confirmed && tr >= (double)FR_BEAM_CONFIRM_TRAVEL) {
            double mx=(double)beamPos.x-b->firstBeamPos.x;
            double my=(double)beamPos.y-b->firstBeamPos.y;
            double mz=(double)beamPos.z-b->firstBeamPos.z;
            double ox=(double)beamPos.x-b->launchPlayerPos.x;
            double oy=(double)beamPos.y-b->launchPlayerPos.y;
            double oz=(double)beamPos.z-b->launchPlayerPos.z;
            if(mx*ox + my*oy + mz*oz < 0.0) {
                b->ignoreBeamId=beamId;
                b->ignoreLastTickSeq=b->tickSeq;
                FRBeamResetActive(b);
                return FR_BEAM_CALC_REJECTED;
            }
            if(FRDistance2(beamPos, b->playerPos) >=
               (double)FR_BEAM_MIN_PLAYER_SEP * FR_BEAM_MIN_PLAYER_SEP) {
                b->confirmed=true;
            }
        }
        /* Detect wall/enemy stop before kill bit flips. */
        if(b->confirmed && b->maxTravel >= FR_BEAM_MIN_TRAVEL_STOP &&
           step2 < (double)FR_BEAM_STOP_DIST * FR_BEAM_STOP_DIST) {
            if(++b->stallFrames >= 2u) {
                b->ended=true;
                b->endSafePos=FRBeamSafePoint(b->launchPlayerPos, b->prevBeamPos,
                                              b->lastBeamPos, true);
                b->ignoreBeamId=beamId;
                b->ignoreLastTickSeq=b->tickSeq;
                return FR_BEAM_CALC_ENDED;
            }
        } else {
            b->stallFrames=0;
        }
        return FR_BEAM_CALC_UPDATED;
    }

    /* Protect an already-confirmed flying beam from being hijacked by another
     * actor; allow a new exact PlayerBeam to supersede an older one. */
    if(b->active && b->beamId!=beamId) {
        if(b->confirmed && !exactBeam) return FR_BEAM_CALC_IGNORED;
        if(!b->confirmed && !exactBeam && b->maxTravel >= 0.20f)
            return FR_BEAM_CALC_IGNORED;
    }

    /* Candidate new beam: must be alive, player in active gameplay with
     * FlyingRaijin selected, R pressed/held recently, and spawned near Link. */
    if(killed || !b->contextOk || !b->runeSelected || b->session==0)
        return FR_BEAM_CALC_IGNORED;
    if(!b->lastRHeldNs || now < b->lastRHeldNs ||
       now - b->lastRHeldNs > FR_BEAM_R_WINDOW_NS)
        return FR_BEAM_CALC_IGNORED;
    if(!FRFinite(b->playerPos))return FR_BEAM_CALC_IGNORED;
    double d2=FRDistance2(beamPos, b->playerPos);
    if(d2 > (double)FR_BEAM_SPAWN_MAX_DIST * FR_BEAM_SPAWN_MAX_DIST)
        return FR_BEAM_CALC_IGNORED;
    if(!exactBeam && d2 > 1.5*1.5 && FRFinite(b->playerFwd)) {
        double fx=b->playerFwd.x, fz=b->playerFwd.z;
        double fn=sqrt(fx*fx+fz*fz);
        if(fn>0.01) {
            double rx=(double)beamPos.x-b->playerPos.x;
            double rz=(double)beamPos.z-b->playerPos.z;
            double rn=sqrt(rx*rx+rz*rz);
            if(rn>0.01 && (rx*fx + rz*fz)/(rn*fn) < -0.35) {
                b->ignoreBeamId=beamId;
                b->ignoreLastTickSeq=b->tickSeq;
                return FR_BEAM_CALC_REJECTED;
            }
        }
    }

    b->active=true;b->exactBeam=exactBeam;b->confirmed=exactBeam;
    b->consumed=false;b->ended=false;
    b->beamId=beamId;b->beamSession=b->session;
    b->spawnNs=now;b->lastSeenNs=now;b->lastTickSeq=b->tickSeq;
    b->launchPlayerPos=b->playerPos;
    b->firstBeamPos=beamPos;b->prevBeamPos=beamPos;b->lastBeamPos=beamPos;
    b->maxTravel=0.0f;b->stallFrames=0;
    b->bufferedL=false;b->bufferedLNs=0;
    return FR_BEAM_CALC_STARTED;
}

/* Evaluated on frPost after updating player context. */
static inline FRBeamAction FRBeamStepPlayer(FRBeamState *b, uint64_t now,
                                            bool allowed, unsigned blockReason,
                                            bool freshL, bool coreBusy) {
    FRBeamAction act={0};
    if(!b->active)return act;
    if(b->beamSession != b->session) {
        FRBeamResetActive(b);
        return act;
    }

    /* Vanish detection: beam destroyed without a killed=1 calc tick. */
    if(!b->ended && b->contextOk &&
       b->tickSeq >= b->lastTickSeq + FR_BEAM_VANISH_TICKS &&
       now >= b->lastSeenNs && now - b->lastSeenNs >= FR_BEAM_VANISH_NS) {
        b->ended=true;
        b->endSafePos=FRBeamSafePoint(b->launchPlayerPos, b->prevBeamPos,
                                      b->lastBeamPos, b->maxTravel>0.05f);
        b->ignoreBeamId=b->beamId;
        b->ignoreLastTickSeq=b->tickSeq;
    }

    /* Buffer L briefly if tapped during throw-recovery (blockReason==5) while
     * the player's sword beam is flying. */
    if(!b->consumed && b->runeSelected && b->contextOk && freshL && !allowed &&
       blockReason==5u) {
        b->bufferedL=true;
        b->bufferedLNs=now;
        act.consumeL=true;
    }
    bool bufValid=b->bufferedL && now>=b->bufferedLNs &&
                  (now - b->bufferedLNs) <= FR_BEAM_L_BUFFER_NS;
    if(b->bufferedL && !bufValid) { b->bufferedL=false; b->bufferedLNs=0; }

    /* Case 1: Beam ended (impact/kill/vanish). */
    if(b->ended) {
        bool wasConsumed=b->consumed;
        bool wasConfirmed=b->confirmed;
        FRVec3 land=b->endSafePos;
        /* If user tapped L during throw-recovery right before a short-range
         * beam landed, wait up to the remaining buffer window for recovery
         * (blockReason==5) to finish so the buffered warp executes cleanly. */
        if(!wasConsumed && wasConfirmed && bufValid && !allowed && blockReason==5u &&
           b->runeSelected && !coreBusy) {
            return act;
        }
        bool wantWarp=bufValid && allowed && !coreBusy && b->runeSelected;
        FRBeamResetActive(b);
        if(!wasConsumed && wasConfirmed && b->runeSelected && !coreBusy &&
           FRInside(b->playerPos, land)) {
            act.destination=land;
            act.kind=wantWarp ? FR_BEAM_ACT_ANCHOR_AND_WARP : FR_BEAM_ACT_SET_ANCHOR;
            act.consumeL=act.consumeL || wantWarp;
        }
        return act;
    }

    /* Case 2: Beam is still flying -> fresh (or buffered) L chase-warps Link
     * straight to the beam's safe position and ignores this beam ID so its
     * later death will NOT overwrite Link's departure retreat anchor. */
    if(!b->consumed && b->confirmed && b->runeSelected && allowed && !coreBusy &&
       (freshL || bufValid)) {
        FRVec3 dest=FRBeamSafePoint(b->launchPlayerPos, b->prevBeamPos,
                                    b->lastBeamPos, b->maxTravel>0.05f);
        if(FRInside(b->playerPos, dest)) {
            b->ignoreBeamId=b->beamId;
            b->ignoreLastTickSeq=b->tickSeq;
            FRBeamResetActive(b);
            act.kind=FR_BEAM_ACT_CHASE_WARP;
            act.destination=dest;
            act.consumeL=true;
        }
    }
    return act;
}
#endif
