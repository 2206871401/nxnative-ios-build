// Experimental build-specific native rune/coordinate-anchor integration.
// No input synthesis, code-page patches, UIKit overlays, or IPA modifications.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach/mach.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdarg.h>
#include <time.h>
#include "FlyingRaijinCore.h"
#include "HookChainCore.h"
#include "BuildProfile.h"
#include "NativeProfile.h"
#include "TravelProfile.h"
#include "SelectionMemory.h"
#include "SwordBeamProfile.h"
#include "SwordBeamCore.h"

#define FR_NORMAL_VTABLE 0x1cd60a0u
#define FR_UI_VTABLE 0x1cf51d8u
#define FR_ITEM_VTABLE 0x1cdb890u
#define FR_RUNE_ID 8
typedef struct {uintptr_t lo,hi;} FRRange;
typedef struct {float v[12];} FRMatrix;
typedef struct {const uint16_t *text;int length,padding;} FRTextView;
typedef struct {uintptr_t table;const char *text;} FRSafeString;

static uint64_t (*frCheatsKeys)(void);
static void *frModuleArray;
static int *frModuleCount;
static uintptr_t frBase;
static _Atomic(unsigned) frPhase,frFailedRVA,frInstallReason;
static _Atomic(bool) frForeground,frEnabled,frMenuOpen;
static _Atomic(uint64_t) frFrames,frWorldEpoch;
static _Atomic(int) frSelectedRune;
static _Atomic(unsigned) frLastEvent,frEventSerial;
static _Atomic(float) frPublishedPos[3],frPublishedAnchor[3];
static _Atomic(unsigned) frQueueProof,frBlockReason;
static _Atomic(uint64_t) frHeldLast,frRemainingNS;
static _Atomic(bool) frAnchorActive,frPendingActive;
static _Atomic(unsigned) frActionRVA,frPathVisited,frPathDepth;
static _Atomic(unsigned) frLPresses,frPressBlock;
static _Atomic(int) frPressRune;
static _Atomic(unsigned) frMenuBuilds,frMenuRows,frVanillaRows,frFocusRune;
static _Atomic(unsigned) frItemVisits,frCustomDraws,frIconRequests,frIconStatus;
static bool frPreviousL;
static void (*frOriginalTick)(void *);
static void *(*frGetCharacter)(void *);
static void (*frSetVelocity)(void *,const FRVec3 *);
static void (*frQueueWarp)(void *,const FRMatrix *);
static void (*frAiChangeIndex)(void *,unsigned,void *);
static int (*frRuneGet)(void *);
static void (*frRuneSet)(void *,int),(*frUiDisplayRune)(void *,int);
static _Atomic(uint64_t) frSelectionState;
static _Atomic(bool) frSelectionHUDDirty;
static _Atomic(unsigned) frRuneReloads,frRuneRestores,frRuneRestoreFailures;
static _Atomic(int) frRuneLoaded;
static void (*frUiMapSlots)(void *);
static void (*frListOpen)(void *,unsigned,unsigned);
static int (*frSetText)(void *,const char *,const FRTextView *,bool,bool);
static unsigned (*frItemIndex)(void *);
static void (*frLoadIcon)(void *,const FRSafeString *,unsigned);
static void (*frIconKind)(void *,int);
static void (*frUiResourceBegin)(void),(*frUiResourceEnd)(void);
static FRCore frCore;
static void *frActor;
static FRMatrix frRequestedTransform;
static uint64_t frLastTick;
static bool frSawQueue;
static FILE *frFile;
static dispatch_queue_t frLogQueue;
static dispatch_source_t frTimer;
static id frActiveObserver,frInactiveObserver;

#include "HostBinding.h"
#include "BlueFlame.h"

static uint8_t frU8(const void *p,size_t off) {return *((const uint8_t *)p+off);}
static void (*frOriginalBeamEnter)(void *,void *);
static void (*frOriginalBeamCalc)(void *);
static void (*frOriginalBeamLeave)(void *);
static _Atomic(bool) frBeamReady,frBeamActivePub;
static _Atomic(unsigned) frBeamBadRVA,frBeamStatus,frBeamActorVt;
static _Atomic(unsigned) frBeamEnters,frBeamCalcs,frBeamLeaves;
static _Atomic(unsigned) frBeamSeen,frBeamRejected,frBeamChases,frBeamMarks;
static _Atomic(float) frBeamPublishedPos[3];
static os_unfair_lock frBeamLock=OS_UNFAIR_LOCK_INIT;
static FRBeamState frBeam;
static uint64_t frTickSeq;

static void frNote(unsigned code) {
    atomic_store_explicit(&frLastEvent,code,memory_order_relaxed);
    atomic_fetch_add_explicit(&frEventSerial,1,memory_order_release);
}
static void frPublish(_Atomic(float) out[3],FRVec3 p) {
    atomic_store(out,p.x);atomic_store(out+1,p.y);atomic_store(out+2,p.z);
}
static void frBeamObserveAction(void *action,bool leaving) {
    if(!atomic_load_explicit(&frEnabled,memory_order_acquire))return;
    if(!frMapped((uintptr_t)action,0x18,VM_PROT_READ))return;
    void *beamActor=(void *)frPtr(action,8);
    if(!beamActor || !frMapped((uintptr_t)beamActor,FR_BEAM_FLAGS_OFFSET+4u,VM_PROT_READ))return;
    uintptr_t actorVt=frPtr(beamActor,0);
    if(actorVt<frBase || actorVt>=frBase+FR_PBEAM_MAIN_IMG_SIZE)return;
    atomic_store_explicit(&frBeamActorVt,(unsigned)(actorVt-frBase),memory_order_relaxed);
    if(actorVt==frBase+FR_PLAYER_VTABLE)return; /* never track Link himself */
    FRVec3 bpos={frFloat(beamActor,FR_BEAM_MTX_OFFSET+0x0cu),
                 frFloat(beamActor,FR_BEAM_MTX_OFFSET+0x1cu),
                 frFloat(beamActor,FR_BEAM_MTX_OFFSET+0x2cu)};
    bool killed=leaving || ((frU8(beamActor,FR_BEAM_FLAGS_OFFSET)&FR_BEAM_FLAG_KILLED)!=0);
    uint64_t now=frNow();
    os_unfair_lock_lock(&frBeamLock);
    FRBeamCalcEvent ev=FRBeamOnCalc(&frBeam,(uintptr_t)beamActor,bpos,killed,now);
    bool active=frBeam.active;
    FRVec3 pubPos=frBeam.lastBeamPos;
    os_unfair_lock_unlock(&frBeamLock);
    if(ev==FR_BEAM_CALC_STARTED)atomic_fetch_add_explicit(&frBeamSeen,1,memory_order_relaxed);
    else if(ev==FR_BEAM_CALC_REJECTED)atomic_fetch_add_explicit(&frBeamRejected,1,memory_order_relaxed);
    atomic_store_explicit(&frBeamActivePub,active,memory_order_relaxed);
    if(active && FRFinite(pubPos))frPublish(frBeamPublishedPos,pubPos);
}
static void frBeamEnter(void *action,void *params) {
    if(frOriginalBeamEnter)frOriginalBeamEnter(action,params);
    atomic_fetch_add_explicit(&frBeamEnters,1,memory_order_relaxed);
    frBeamObserveAction(action,false);
}
static void frBeamCalc(void *action) {
    if(frOriginalBeamCalc)frOriginalBeamCalc(action);
    atomic_fetch_add_explicit(&frBeamCalcs,1,memory_order_relaxed);
    frBeamObserveAction(action,false);
}
static void frBeamLeave(void *action) {
    atomic_fetch_add_explicit(&frBeamLeaves,1,memory_order_relaxed);
    frBeamObserveAction(action,true);
    if(frOriginalBeamLeave)frOriginalBeamLeave(action);
}
/* Optional Master Sword Beam linkage via PlayerBeam ActionBase vtable
 * (0x1c8dc18). Never blocks core FlyingRaijin install. */
static void frBindSwordBeam(uintptr_t base) {
    atomic_store(&frBeamReady,false);atomic_store(&frBeamBadRVA,0);
    if(!frMapped(base+FR_PBEAM_ACTION_CTOR_RVA,4,VM_PROT_READ|VM_PROT_EXECUTE) ||
       !frMapped(base+FR_PBEAM_ACTION_ENTER_RVA,4,VM_PROT_READ|VM_PROT_EXECUTE)) {
        atomic_store(&frBeamBadRVA,FR_PBEAM_ACTION_ENTER_RVA);
        atomic_store(&frBeamStatus,1);return;
    }
    uintptr_t vt=base+FR_PBEAM_ACTION_VTABLE_RVA;
    uintptr_t enterCell=vt+FR_PBEAM_VT_ENTER_SLOT*8u;
    uintptr_t leaveCell=vt+FR_PBEAM_VT_LEAVE_SLOT*8u;
    uintptr_t calcCell=vt+FR_PBEAM_VT_CALC_SLOT*8u;
    if(!frMapped(vt,(FR_PBEAM_VT_CALC_SLOT+1u)*8u,VM_PROT_READ) ||
       !frMapped(enterCell,8,VM_PROT_READ|VM_PROT_WRITE) ||
       !frMapped(leaveCell,8,VM_PROT_READ|VM_PROT_WRITE) ||
       !frMapped(calcCell,8,VM_PROT_READ|VM_PROT_WRITE)) {
        atomic_store(&frBeamBadRVA,FR_PBEAM_ACTION_VTABLE_RVA);
        atomic_store(&frBeamStatus,2);return;
    }
    uintptr_t enterFn=frPtr((void *)enterCell,0);
    uintptr_t leaveFn=frPtr((void *)leaveCell,0);
    uintptr_t calcFn=frPtr((void *)calcCell,0);
    if(enterFn!=base+FR_PBEAM_ACTION_ENTER_RVA ||
       leaveFn<base || leaveFn>=base+FR_PBEAM_MAIN_TEXT_SIZE ||
       calcFn<base || calcFn>=base+FR_PBEAM_MAIN_TEXT_SIZE ||
       !frMapped(leaveFn,4,VM_PROT_READ|VM_PROT_EXECUTE) ||
       !frMapped(calcFn,4,VM_PROT_READ|VM_PROT_EXECUTE)) {
        atomic_store(&frBeamBadRVA,FR_PBEAM_ACTION_VTABLE_RVA);
        atomic_store(&frBeamStatus,3);return;
    }
    frOriginalBeamEnter=(void *)enterFn;
    frOriginalBeamLeave=(void *)leaveFn;
    frOriginalBeamCalc=(void *)calcFn;
    uintptr_t expEnter=enterFn,expLeave=leaveFn,expCalc=calcFn;
    if(!atomic_compare_exchange_strong((_Atomic(uintptr_t) *)enterCell,&expEnter,(uintptr_t)frBeamEnter)) {
        atomic_store(&frBeamStatus,4);return;
    }
    if(!atomic_compare_exchange_strong((_Atomic(uintptr_t) *)leaveCell,&expLeave,(uintptr_t)frBeamLeave)) {
        uintptr_t cur=(uintptr_t)frBeamEnter;
        atomic_compare_exchange_strong((_Atomic(uintptr_t) *)enterCell,&cur,enterFn);
        atomic_store(&frBeamStatus,4);return;
    }
    if(!atomic_compare_exchange_strong((_Atomic(uintptr_t) *)calcCell,&expCalc,(uintptr_t)frBeamCalc)) {
        uintptr_t curL=(uintptr_t)frBeamLeave,curE=(uintptr_t)frBeamEnter;
        atomic_compare_exchange_strong((_Atomic(uintptr_t) *)leaveCell,&curL,leaveFn);
        atomic_compare_exchange_strong((_Atomic(uintptr_t) *)enterCell,&curE,enterFn);
        atomic_store(&frBeamStatus,4);return;
    }
    atomic_store(&frBeamStatus,5);
    atomic_store_explicit(&frBeamReady,true,memory_order_release);
}
static bool frFingerprint(uintptr_t base,unsigned off,const unsigned char *bytes,size_t n) {
    if(!frMapped(base+off,n,VM_PROT_READ|VM_PROT_EXECUTE) || memcmp((void *)(base+off),bytes,n)) {
        atomic_store(&frFailedRVA,off);return false;
    }
    return true;
}
static uint64_t frPoll(void) {
    if(!frCheatsKeys)return 0;
    return frCheatsKeys()&UINT64_C(0xffff);
}
static void *frChild(void *ai,void *actor) {
    if(!frMapped((uintptr_t)ai,0x38,VM_PROT_READ) || frPtr(ai,8)!=(uintptr_t)actor)return NULL;
    unsigned n=frU32(ai,0x28),i=frU16(ai,0x1c);
    uintptr_t a=frPtr(ai,0x30);
    if(n>256 || i>=n || !frMapped(a,n*8u,VM_PROT_READ))return NULL;
    return (void *)frPtr((void *)a,i*8u);
}
static void *frNormal(void *actor) {
    if(!frMapped((uintptr_t)actor,0x2200,VM_PROT_READ) ||
       frPtr(actor,0)!=frBase+FR_PLAYER_VTABLE)return NULL;
    void *p=(void *)frPtr(actor,0x558);
    for(unsigned i=0;i<12;i++) {
        if(!frMapped((uintptr_t)p,0x38,VM_PROT_READ) || frPtr(p,8)!=(uintptr_t)actor)return NULL;
        if(frPtr(p,0)==frBase+FR_NORMAL_VTABLE)return p;
        p=frChild(p,actor);
    }
    return NULL;
}
static void *frRuneManager(void) {
    if(!frBase || !frMapped(frBase+0x1d690b0,8,VM_PROT_READ))return NULL;
    // This ELF GOT entry names the singleton STORAGE, not the manager object.
    // Match the original L-use routine: LDR GOT -> LDR singleton -> method.
    uintptr_t cell=frPtr((void *)(frBase+0x1d690b0),0);
    if(cell!=frBase+0x1e0cd40 || !frMapped(cell,8,VM_PROT_READ))return NULL;
    void *p=(void *)frPtr((void *)cell,0);
    return frMapped((uintptr_t)p,0x250,VM_PROT_READ)?p:NULL;
}
static int frCurrentRune(void) {
    void *p=frRuneManager();return p?frRuneGet(p):-1;
}
static void frRememberRuneChoice(int rune) {
    if(rune< -1 || rune>FR_RUNE_ID)return;
    uint64_t old=atomic_load(&frSelectionState),next;
    do {next=FRSelectionChoice(old,rune);}
    while(!atomic_compare_exchange_weak(&frSelectionState,&old,next));
}
static void frObserveStableRune(void) {
    uint64_t old=atomic_load(&frSelectionState);
    if(old&(FR_SEL_PENDING|FR_SEL_BUSY))return;
    void *manager=frRuneManager();if(!manager)return;
    uint64_t next=FRSelectionObserve(old,frRuneGet(manager));
    if(next!=old)atomic_compare_exchange_strong(&frSelectionState,&old,next);
}
static void frSelectionOnTransition(void) {
    uint64_t old=atomic_load(&frSelectionState),next;
    do {next=FRSelectionTransition(old);}
    while(!atomic_compare_exchange_weak(&frSelectionState,&old,next));
}
static bool frRestoreSelectedRune(void) {
    if(atomic_load(&frMenuOpen))return false;
    void *manager=frRuneManager();if(!manager)return false;
    int current=frRuneGet(manager);
    uint64_t old=atomic_load(&frSelectionState);
    if(!FRSelectionNeedsRestore(old,current))return false;
    uint64_t claim=FRSelectionClaim(old);
    if(!atomic_compare_exchange_strong(&frSelectionState,&old,claim))return false;
    // A menu that opened during the claim gets priority over restoration.
    bool ok=false,changed=false;
    if(!atomic_load(&frMenuOpen)) {
        if(frRuneGet(manager)!=FR_RUNE_ID){frRuneSet(manager,FR_RUNE_ID);changed=true;}
        ok=frRuneGet(manager)==FR_RUNE_ID;
        if(ok) {
            if(changed || (old&FR_SEL_PENDING))atomic_store(&frSelectionHUDDirty,true);
            if(changed)atomic_fetch_add(&frRuneRestores,1);
        } else atomic_fetch_add(&frRuneRestoreFailures,1);
    }
    uint64_t expected=claim;
    atomic_compare_exchange_strong(&frSelectionState,&expected,FRSelectionFinish(claim,ok));
    return ok;
}
static FRVec3 frPosition(void *actor) {
    return (FRVec3){frFloat(actor,0x1770),frFloat(actor,0x1774),frFloat(actor,0x1778)};
}
// Locate an existing normal-action path to PlayerFall. Changes go through the
// original Ai::changeChild(index,params), so native leave/enter owns cleanup.
typedef struct {void *nodes[12];unsigned index[12],depth,visited;} FRActionPath;
static bool frFallPath(void *node,void *actor,FRActionPath *path,unsigned depth) {
    if(depth>=11 || ++path->visited>512 || !frMapped((uintptr_t)node,0x38,VM_PROT_READ) ||
       frPtr(node,8)!=(uintptr_t)actor)return false;
    uintptr_t vt=frPtr(node,0);
    if(vt!=frBase+FR_NORMAL_VTABLE &&
       (!frMapped(vt+20u*8u,8,VM_PROT_READ) || frPtr((void *)vt,20u*8u)!=frBase+0x1536ebc))return false;
    unsigned n=frU32(node,0x28);uintptr_t list=frPtr(node,0x30);
    if(n>256 || !frMapped(list,n*8u,VM_PROT_READ))return false;
    for(unsigned i=0;i<n;i++) {
        void *child=(void *)frPtr((void *)list,i*8u);
        if(!frMapped((uintptr_t)child,0x20,VM_PROT_READ) || frPtr(child,8)!=(uintptr_t)actor)continue;
        path->nodes[depth]=node;path->index[depth]=i;
        if(frPtr(child,0)==frBase+0x1cccc30){path->depth=depth+1;return true;}
        if(frFallPath(child,actor,path,depth+1))return true;
    }
    return false;
}
static bool frReleaseAction(void *normal,void *actor) {
    FRActionPath path={0};bool found=frFallPath(normal,actor,&path,0);
    atomic_store(&frPathVisited,path.visited);atomic_store(&frPathDepth,path.depth);
    if(!found)return false;
    for(unsigned i=0;i<path.depth;i++) {
        if(i && frChild(path.nodes[i-1],actor)!=path.nodes[i])return false;
        frAiChangeIndex(path.nodes[i],path.index[i],NULL);
        void *active=frChild(path.nodes[i],actor);
        if(!active || (i+1<path.depth ? active!=path.nodes[i+1] :
           frPtr(active,0)!=frBase+0x1cccc30))return false;
    }
    return true;
}
static bool frTravelState(void *normal,void *actor,bool *release) {
    *release=false;
    void *node=frChild(normal,actor);
    for(unsigned depth=0;depth<12;depth++) {
        if(!frMapped((uintptr_t)node,0x38,VM_PROT_READ) || frPtr(node,8)!=(uintptr_t)actor)return false;
        uintptr_t vt=frPtr(node,0);
        atomic_store(&frActionRVA,vt>=frBase?(unsigned)(vt-frBase):0);
        for(unsigned i=0;i<sizeof FR_TRAVEL_VTABLES/sizeof FR_TRAVEL_VTABLES[0];i++)
            if(vt==frBase+FR_TRAVEL_VTABLES[i]) {
                *release=FRNeedsFallReset((unsigned)(vt-frBase));return true;
            }
        if(!frMapped(vt+20*8,8,VM_PROT_READ) || frPtr((void *)vt,20*8)!=frBase+0x1536ebc)return false;
        node=frChild(node,actor);
    }
    return false;
}
static bool frOwnQueuedTransform(void *actor) {
    return frActor==actor && frMapped((uintptr_t)actor,0x2200,VM_PROT_READ) &&
        frPtr(actor,0)==frBase+FR_PLAYER_VTABLE &&
        !memcmp((uint8_t *)actor+0x1740,&frRequestedTransform,sizeof frRequestedTransform);
}
static void frCancelOwnedWarp(void) {
    void *actor=frActor;
    if(!frOwnQueuedTransform(actor))return;
    // Match the native producer's mutex order. Clear only an outstanding
    // request whose complete matrix still equals this plugin's own copy.
    void (*lock)(void *)=(void *)(frBase+0xeaff08);
    void (*unlock)(void *)=(void *)(frBase+0xeaff18);
    lock((uint8_t *)actor+0x1700);
    lock((uint8_t *)actor+0xca0);
    if(frOwnQueuedTransform(actor)) {
        uint32_t flags=frU32(actor,0xce0)&~0x80u;
        memcpy((uint8_t *)actor+0xce0,&flags,4);
    }
    unlock((uint8_t *)actor+0xca0);
    unlock((uint8_t *)actor+0x1700);
}
static void frPost(void *actor) {
    if(frOriginalTick)frOriginalTick(actor);
    if(!atomic_load_explicit(&frEnabled,memory_order_acquire))return;
    atomic_fetch_add(&frFrames,1);
    uint64_t now=frNow(),held=frPoll();
    atomic_store(&frHeldLast,held);
    bool stale=!frLastTick || now<frLastTick || now-frLastTick>UINT64_C(200000000);
    frLastTick=now;
    if(!frMapped((uintptr_t)actor,0x2200,VM_PROT_READ))return;
    FRVec3 pos=frPosition(actor);frPublish(frPublishedPos,pos);
    void *normal=frNormal(actor);
    bool foreground=atomic_load(&frForeground),menu=atomic_load(&frMenuOpen);
    if(foreground && normal && !menu) {
        if(stale && (atomic_load(&frSelectionState)&FR_SEL_WANT)) {
            frSelectionOnTransition();
            atomic_store(&frSelectionHUDDirty,true);
        }
        (void)frRestoreSelectedRune();
        if(!stale)frObserveStableRune();
    }
    int rune=frCurrentRune();atomic_store(&frSelectedRune,rune);
    bool ownQueue=frCore.pending && frActor==actor;
    bool busy=(frU32(actor,0xce0)&0x80)!=0;
    bool release=false,travel=normal && frTravelState(normal,actor,&release);
    // Allow Flying Raijin during melee attacks (PlayerAttack) and combat
    // slow-mo/bullet-time (Flurry Rush, midair bow, dodge-ready) as well;
    // keep the foreign-warp guard (busy && !ownQueue) so an in-flight
    // CombatRush or native warp is never overwritten.
    unsigned blocked=!foreground?1u:menu?2u:!normal?3u:stale?4u:!travel?5u:
        (busy && !ownQueue)?8u:0u;
    bool allowed=blocked==0;
    atomic_store(&frBlockReason,blocked);
    bool down=(held&FR_BUTTON_L)!=0;
    bool freshL=down && !frPreviousL;
    if(freshL) {
        atomic_store(&frPressRune,rune);atomic_store(&frPressBlock,blocked);
        atomic_fetch_add(&frLPresses,1);
    }
    frPreviousL=down;
    uint64_t session=((uintptr_t)actor ^ (atomic_load(&frWorldEpoch)<<32));
    FRVec3 playerFwd={frFloat(actor,0x3a0),0.0f,frFloat(actor,0x3c0)};
    FRBeamAction beamAct={0};
    if(atomic_load_explicit(&frBeamReady,memory_order_acquire)) {
        bool beamCtx=foreground && normal && !menu && !stale;
        os_unfair_lock_lock(&frBeamLock);
        FRBeamUpdatePlayerContext(&frBeam,now,++frTickSeq,session,held,beamCtx,
                                  rune==FR_RUNE_ID,pos,playerFwd);
        beamAct=FRBeamStepPlayer(&frBeam,now,allowed,blocked,freshL,
                                 frCore.pending || frCore.placing);
        bool bActive=frBeam.active;
        FRVec3 bPub=frBeam.lastBeamPos;
        os_unfair_lock_unlock(&frBeamLock);
        atomic_store_explicit(&frBeamActivePub,bActive,memory_order_relaxed);
        if(bActive && FRFinite(bPub))frPublish(frBeamPublishedPos,bPub);
    }
    FRVec3 root={frFloat(actor,0x3a4),frFloat(actor,0x3b4),frFloat(actor,0x3c4)};
    bool proof=ownQueue && frSawQueue && !busy && frOwnQueuedTransform(actor) &&
        FRFinite(root) && FRDistance2(root,frCore.destination)<=
            (double)FR_CONFIRM_DISTANCE*FR_CONFIRM_DISTANCE;
    FRFrame f={.now=now,.session=session,
        .held=held,.position=pos,.allowed=allowed,
        .selected=(rune==FR_RUNE_ID) && !beamAct.consumeL,
        .syncConfirmed=proof,.syncTicket=frCore.ticket,
        .warpFailed=ownQueue && busy && !frOwnQueuedTransform(actor)};
    FRResult r=FRUpdate(&frCore,f);
    if(r.anchorCleared)frNote(30u+(unsigned)r.reason);
    if(r.cancelOwnedWarp){frCancelOwnedWarp();frSawQueue=false;frNote(20u+(unsigned)r.reason);}
    if(r.command==FR_NONE && !frCore.pending && !frCore.placing) {
        if(beamAct.kind==FR_BEAM_ACT_SET_ANCHOR) {
            if(FRSetAnchor(&frCore,now,beamAct.destination)) {
                atomic_fetch_add(&frBeamMarks,1);frNote(5);
            }
        } else if(beamAct.kind==FR_BEAM_ACT_CHASE_WARP ||
                  beamAct.kind==FR_BEAM_ACT_ANCHOR_AND_WARP) {
            if(beamAct.kind==FR_BEAM_ACT_ANCHOR_AND_WARP &&
               FRSetAnchor(&frCore,now,beamAct.destination)) {
                atomic_fetch_add(&frBeamMarks,1);
            }
            if(allowed) {
                r=FRRequestWarpTo(&frCore,now,pos,beamAct.destination);
                if(r.command==FR_QUEUE_WARP)atomic_fetch_add(&frBeamChases,1);
            }
        }
    }
    if(r.command==FR_PLACE) {
        bool ok=FRAcknowledgePlacement(&frCore,r.ticket,now,FRFinite(r.destination));
        frNote(ok?1:101);
    } else if(r.command==FR_QUEUE_WARP) {
        FRMatrix source;memcpy(&source,(const uint8_t *)actor+0x398,sizeof source);
        if(!FRUprightTransform(frRequestedTransform.v,source.v,r.destination) ||
           (release && (!normal || !frReleaseAction(normal,actor)))) {
            FRRejectQueue(&frCore,r.ticket);frNote(102);
        } else {
            frActor=actor;
            frQueueWarp(actor,&frRequestedTransform);
            frSawQueue=(frU32(actor,0xce0)&0x80)!=0;
            if(!frSawQueue){FRRejectQueue(&frCore,r.ticket);frNote(103);}else frNote(2);
        }
    } else if(r.command==FR_SWAP_CONFIRMED) {
        void *character=frGetCharacter(actor);
        if(character && frMapped((uintptr_t)character,0x2a8,VM_PROT_READ|VM_PROT_WRITE) &&
           frMapped(frPtr(character,8),0xc0,VM_PROT_READ)) {
            FRVec3 stopped={0};frSetVelocity(character,&stopped);
        }
        atomic_fetch_add(&frQueueProof,1);frSawQueue=false;frNote(3);
    }
    if(frCore.hasAnchor)frPublish(frPublishedAnchor,frCore.anchor);
    atomic_store(&frAnchorActive,frCore.hasAnchor);atomic_store(&frPendingActive,frCore.pending);
    uint64_t age=now>=frCore.created?now-frCore.created:FR_LIFETIME_NS;
    atomic_store(&frRemainingNS,frCore.hasAnchor && age<FR_LIFETIME_NS?FR_LIFETIME_NS-age:0);
    frSyncBlueFlame(&frCore,actor,now,foreground && normal && !menu && !stale);
}

// Native rune UI. Its original item list is restored before native teardown;
// plugin-owned storage is never passed to the game's allocator for deletion.
static void (*frOriginalUiEnter)(void *),(*frOriginalUiLeave)(void *),(*frOriginalUiUpdate)(void *);
static void (*frOriginalUiUnload)(void *),(*frOriginalUiDtor)(void *),(*frOriginalUiDelete)(void *);
static void (*frOriginalUiReload)(void *);
static void (*frOriginalItemRefresh)(void *),(*frOriginalItemEnter)(void *),(*frOriginalItemUpdate)(void *);
static void *frScreen;
static uintptr_t frSavedSlots;
static unsigned frSavedCapacity,frCustomSlot;
static unsigned frSavedCount;
static int32_t frSlots[9];
typedef struct {void *item;bool requested;} FRIconState;
static FRIconState frIcons[32];
static bool frHudRequested;

// The original info provider rejects rune ID8 and blanks its capture part.
// Restore that part through the same native API used by valid vanilla runes.
// Obj_Camera exists in this IPA; no custom file, texture or FS hook is needed.
static bool frRequestStockIcon(void *manager,void *part) {
    if(!frMapped((uintptr_t)manager,0x38,VM_PROT_READ) ||
       !frMapped((uintptr_t)part,0x50,VM_PROT_READ)){atomic_store(&frIconStatus,1);return false;}
    unsigned n=frU32(manager,8);uintptr_t buffers=frPtr(manager,0x10);
    if(!n || n>16 || !frMapped(buffers,n*0x50u,VM_PROT_READ)) {
        atomic_store(&frIconStatus,2);return false;
    }
    if(!frMapped(frBase+0x1e3f518,8,VM_PROT_READ) ||
       !frMapped(frPtr((void *)(frBase+0x1e3f518),0),0x38,VM_PROT_READ|VM_PROT_WRITE)) {
        atomic_store(&frIconStatus,5);return false;
    }
    FRSafeString name={frPtr((void *)(frBase+0x1d66260),0)+0x10,"Obj_Camera"};
    frIconKind(part,0);
    frUiResourceBegin();frLoadIcon(manager,&name,0);frUiResourceEnd();
    atomic_fetch_add(&frIconRequests,1);atomic_store(&frIconStatus,3);
    return true; // request issued, not proof of GPU presentation
}
static void frShowItem(void *item,bool refresh) {
    if(!frScreen || !frSavedSlots || frU32(frScreen,0x3738)!=4 ||
       !frMapped((uintptr_t)item,0x1c8,VM_PROT_READ))return;
    atomic_fetch_add(&frItemVisits,1);
    unsigned visible=frItemIndex(item);
    bool custom=visible<21 && frU32(frScreen,0x3884+visible*4)==frCustomSlot;
    unsigned slot=0;
    for(;slot<32;slot++)if(frIcons[slot].item==item || !frIcons[slot].item)break;
    if(slot==32){atomic_store(&frIconStatus,4);return;}
    bool requested=false;
    if(custom) {
        atomic_fetch_add(&frCustomDraws,1);
        // Native refresh can blank the type even when the texture is cached.
        frIconKind((uint8_t *)item+0x48,0);
        requested=frIcons[slot].requested && !refresh;
        if(!requested)requested=frRequestStockIcon((uint8_t *)item+0xf0,(uint8_t *)item+0x48);
    }
    frIcons[slot]=(FRIconState){item,requested};
}
static void frItemRefresh(void *p){frOriginalItemRefresh(p);if(atomic_load(&frEnabled))frShowItem(p,true);}
static void frItemEnter(void *p){frOriginalItemEnter(p);if(atomic_load(&frEnabled))frShowItem(p,true);}
static void frItemUpdate(void *p){frOriginalItemUpdate(p);if(atomic_load(&frEnabled))frShowItem(p,false);}
static void frRestoreSlots(void *screen) {
    if(screen!=frScreen || !frSavedSlots)return;
    memcpy((uint8_t *)screen+0x3870,&frSavedSlots,8);
    memcpy((uint8_t *)screen+0x3868,&frSavedCapacity,4);
    memcpy((uint8_t *)screen+0x3880,&frSavedCount,4);
    // Selection uses a separate stable rune ID; UI list indices must not
    // outlive the appended buffer when native leave/destruction runs.
    unsigned zero=0;
    if(frU32(screen,0x3878)>=frSavedCount)memcpy((uint8_t *)screen+0x3878,&zero,4);
    if(frU32(screen,0x387c)>=frSavedCount)memcpy((uint8_t *)screen+0x387c,&zero,4);
    frSavedSlots=0;frSavedCapacity=0;atomic_store(&frMenuOpen,false);
}
static void frTitle(void *screen) {
    if(!frMapped((uintptr_t)screen,0x39c0,VM_PROT_READ))return;
    void *layout=(void *)frPtr(screen,0x30);
    if(!frMapped((uintptr_t)layout,0xa0,VM_PROT_READ))return;
    // Use the Traditional-Chinese spelling for the supplied localized UI.
    static const uint16_t title[]={0x98db,0x96f7,0x795e,0};
    FRTextView view={title,3,0};frSetText(layout,"T_Name_00",&view,true,false);
}
static void frUiEnter(void *screen) {
    // Re-entrant menu entry/category rebuilding must never let native code
    // resize/free the static extension buffer from a preceding entry.
    if(screen==frScreen && frSavedSlots)frRestoreSlots(screen);
    if(atomic_load(&frEnabled))(void)frRestoreSelectedRune();
    atomic_store(&frMenuOpen,true);
    frOriginalUiEnter(screen);
    if(!atomic_load(&frEnabled) || frU32(screen,0x3738)!=4 || frSavedSlots)return;
    unsigned n=frU32(screen,0x3880),capacity=frU32(screen,0x3868);
    uintptr_t slots=frPtr(screen,0x3870);
    if(n>8 || capacity<n || !frMapped(slots,n*4u,VM_PROT_READ)) {frNote(110);return;}
    for(unsigned i=0;i<n;i++) {
        frSlots[i]=(int32_t)frU32((void *)slots,i*4);
        if(frSlots[i]<0 || frSlots[i]>7){frNote(111);return;}
    }
    frScreen=screen;frSavedSlots=slots;frSavedCapacity=capacity;frSavedCount=n;frCustomSlot=n;
    frSlots[n]=FR_RUNE_ID;uintptr_t p=(uintptr_t)frSlots;unsigned count=n+1,cap=9;
    memcpy((uint8_t *)screen+0x3870,&p,8);memcpy((uint8_t *)screen+0x3868,&cap,4);
    memcpy((uint8_t *)screen+0x3880,&count,4);
    if(frCurrentRune()==FR_RUNE_ID) {
        memcpy((uint8_t *)screen+0x3878,&n,4);memcpy((uint8_t *)screen+0x387c,&n,4);
    }
    frUiMapSlots(screen);
    unsigned selected=frU32(screen,0x387c);
    // Native mapping prepends a "no rune" cell when focus is -1. Include
    // that physical cell in the list length so ID8 does not fall off the end.
    unsigned displayCount=count+(selected==UINT32_MAX?1u:0u);
    if(selected>=count)selected=0;
    void *list=(void *)frPtr(screen,0x37a8);
    memset(frIcons,0,sizeof frIcons);
    if(list)frListOpen(list,selected,displayCount);
    atomic_store(&frVanillaRows,n);atomic_store(&frMenuRows,count);
    atomic_fetch_add(&frMenuBuilds,1);
    atomic_store(&frMenuOpen,true);frNote(4);
}
static void frUiLeave(void *p) {
    // Keep the extra entry available to native UI readers while closed.
    // Restore only before native rebuilding, stage unloading or destruction.
    // Do not turn the selected custom slot into the first vanilla slot here.
    bool runeMenu=atomic_load(&frEnabled) && frU32(p,0x3738)==4;
    if(runeMenu) {
        void *manager=frRuneManager();if(manager)frRememberRuneChoice(frRuneGet(manager));
    }
    frOriginalUiLeave(p);
    if(runeMenu) {
        void *manager=frRuneManager();if(manager)frRememberRuneChoice(frRuneGet(manager));
    }
    atomic_store(&frMenuOpen,false);
}
static void frUiUnload(void *p) {
    if(atomic_load(&frEnabled))frSelectionOnTransition();
    frRestoreSlots(p);frScreen=NULL;
    memset(frIcons,0,sizeof frIcons);frHudRequested=false;atomic_store(&frMenuRows,0);
    atomic_store(&frMenuOpen,false);
    atomic_fetch_add(&frWorldEpoch,1);frOriginalUiUnload(p);
}
static void frUiDtor(void *p){frRestoreSlots(p);if(frScreen==p)frScreen=NULL;frOriginalUiDtor(p);}
static void frUiDelete(void *p){frRestoreSlots(p);if(frScreen==p)frScreen=NULL;frOriginalUiDelete(p);}
static void frSyncSelectionHUD(void *p,int rune) {
    if(atomic_load(&frMenuOpen))return;
    bool dirty=atomic_exchange(&frSelectionHUDDirty,false);
    if(dirty)frHudRequested=false;
    if(rune==FR_RUNE_ID && (dirty || frU32(p,0x3700)!=FR_RUNE_ID)) {
        frUiDisplayRune(p,FR_RUNE_ID);frHudRequested=false;
    }
}
static void frUiReload(void *p) {
    if(!atomic_load_explicit(&frEnabled,memory_order_acquire)){frOriginalUiReload(p);return;}
    if(frCurrentRune()==FR_RUNE_ID)frRememberRuneChoice(FR_RUNE_ID);
    uint64_t old=atomic_load(&frSelectionState),next;
    do {next=FRSelectionBeginReload(old);}
    while(!atomic_compare_exchange_weak(&frSelectionState,&old,next));
    atomic_fetch_add(&frRuneReloads,1);
    frOriginalUiReload(p); // original save-data load and display, exactly once
    atomic_store(&frRuneLoaded,frCurrentRune());
    old=atomic_load(&frSelectionState);
    do {next=FRSelectionEndReload(old);}
    while(!atomic_compare_exchange_weak(&frSelectionState,&old,next));
    (void)frRestoreSelectedRune();
    if(frMapped((uintptr_t)p,0x39c0,VM_PROT_READ) && frPtr(p,0x3640))
        frSyncSelectionHUD(p,frCurrentRune());
}
static void frUiUpdate(void *p) {
    frOriginalUiUpdate(p);if(!atomic_load(&frEnabled))return;
    if(!frMapped((uintptr_t)p,0x39c0,VM_PROT_READ) || !frPtr(p,0x3640))return;
    (void)frRestoreSelectedRune();
    int rune=frCurrentRune();atomic_store(&frSelectedRune,rune);
    frSyncSelectionHUD(p,rune);
    if(frU32(p,0x3738)==4 && frSavedSlots && p==frScreen) {
        unsigned index=frU32(p,0x387c);
        atomic_store(&frFocusRune,index<frSavedCount+1?(unsigned)frSlots[index]:UINT32_MAX);
        if(index==frCustomSlot)frTitle(p);
    }
    if(rune==FR_RUNE_ID) {
        frIconKind((uint8_t *)p+0x3650,0);
        if(!frHudRequested)frHudRequested=frRequestStockIcon((uint8_t *)p+0x38e8,(uint8_t *)p+0x3650);
    } else frHudRequested=false;
}

static bool frCompanions(FRChainView *v) {
    for(uint32_t i=1;i<_dyld_image_count();i++) {
        const char *name=_dyld_get_image_name(i);if(!name)continue;
        bool named=strstr(name,"BotWCombatRush") || strstr(name,"BotWForwardSlide");
        const struct mach_header_64 *h=(const void *)_dyld_get_image_header(i);
        if(!h || h->magic!=MH_MAGIC_64 || h->ncmds>4096 || h->sizeofcmds>1024*1024) {
            if(named)return false;continue;
        }
        const FRCompanionProfile *profile=NULL;
        const uint8_t *at=(const void *)(h+1),*end=at+h->sizeofcmds;
        for(uint32_t j=0;j<h->ncmds;j++) {
            if((size_t)(end-at)<8)return false;
            const struct load_command *lc=(const void *)at;
            if(lc->cmdsize<8 || lc->cmdsize>(size_t)(end-at))return false;
            if(lc->cmd==LC_UUID && lc->cmdsize==sizeof(struct uuid_command))
                for(unsigned k=0;k<sizeof FR_COMPANIONS/sizeof FR_COMPANIONS[0];k++)
                    if(!memcmp(((const struct uuid_command *)at)->uuid,FR_COMPANIONS[k].uuid,16))profile=FR_COMPANIONS+k;
            at+=lc->cmdsize;
        }
        if(!profile){if(named)return false;continue;}
        uintptr_t slide=(uintptr_t)_dyld_get_image_vmaddr_slide(i),post=slide+profile->callbackRVA,cell=slide+profile->originalCellRVA;
        if(!frMapped(post,64,VM_PROT_READ|VM_PROT_EXECUTE) || memcmp((void *)post,profile->signature,64) ||
           !frMapped(cell,8,VM_PROT_READ|VM_PROT_WRITE))return false;
        if(profile->kind==1) {
            if(v->combatLoaded)return false;v->combatLoaded=true;v->combatPost=post;v->combatCell=cell;
            v->combatOriginal=frPtr((void *)cell,0);v->combatCellWritable=true;
        } else {
            if(v->slideLoaded)return false;v->slideLoaded=true;v->slidePost=post;v->slideCell=cell;
            v->slideOriginal=frPtr((void *)cell,0);v->slideCellWritable=true;
        }
    }
    return true;
}
typedef struct {uintptr_t cell,expected,replacement;} FRPatch;
static FRPatch frPatches[16];
static unsigned frPatchCount;
static bool frAddPatch(uintptr_t cell,uintptr_t expected,uintptr_t replacement) {
    if(frPatchCount>=16 || !cell || (cell&7) || !expected || !replacement ||
       !frMapped(cell,8,VM_PROT_READ|VM_PROT_WRITE) || frPtr((void *)cell,0)!=expected)return false;
    frPatches[frPatchCount++]=(FRPatch){cell,expected,replacement};return true;
}
__attribute__((noinline)) static void frTryInstall(void) {
    unsigned expectedPhase=0;if(!atomic_compare_exchange_strong(&frPhase,&expectedPhase,1))return;
    unsigned reason=1;
    void *arr=frModuleArray?*(void *const *)frModuleArray:NULL;
    int n=frModuleCount?*frModuleCount:0;
    if(n<1 || !arr)goto retry;
    if((unsigned)n>FR_MODULE_CAPACITY || !frMapped((uintptr_t)arr,(unsigned)n*FR_MODULE_STRIDE,VM_PROT_READ))goto reject;
    void *module=NULL;
    for(int i=0;i<n;i++) {
        void *row=(uint8_t *)arr+i*FR_MODULE_STRIDE;
        if(!strncmp(row,"main",16)){if(module)goto reject;module=row;}
    }
    if(!module)goto retry;
    uintptr_t base=frPtr(module,FR_MODULE_BASE_OFF),size=frPtr(module,FR_MODULE_SIZE_OFF);
    if(!base || !size)goto retry;
    if(size<FR_MODULE_MIN_SIZE || size>0x40000000)goto reject;
    reason=2;
    for(unsigned i=0;i<sizeof FR_NATIVE_SIGNATURES/sizeof FR_NATIVE_SIGNATURES[0];i++) {
        const FRNativeSignature *s=FR_NATIVE_SIGNATURES+i;
        if(!frFingerprint(base,s->rva,s->code,s->length))goto reject;
    }
    if(!frMapped(base+0x1d690b0,8,VM_PROT_READ))goto reject;
    if(frPtr((void *)(base+0x1d690b0),0)<base)goto retry;
    if(frPtr((void *)(base+0x1d690b0),0)!=base+0x1e0cd40)goto reject;
    if(!frFingerprint(base,FR_GET_CHARACTER_RVA,FR_SIG_GET_CHARACTER,sizeof FR_SIG_GET_CHARACTER) ||
       !frFingerprint(base,FR_SET_VELOCITY_RVA,FR_SIG_SET_VELOCITY,sizeof FR_SIG_SET_VELOCITY) ||
       !frFingerprint(base,FR_PLAYER_POST_RVA,FR_SIG_PLAYER_POST,sizeof FR_SIG_PLAYER_POST) ||
       !frFingerprint(base,FR_PLAYER_WARP_RVA,FR_SIG_PLAYER_WARP,sizeof FR_SIG_PLAYER_WARP) ||
       !frFingerprint(base,FR_ACTOR_WARP_SYNC_RVA,FR_SIG_ACTOR_WARP_SYNC,sizeof FR_SIG_ACTOR_WARP_SYNC) ||
       !frFingerprint(base,FR_CHARACTER_WARP_RVA,FR_SIG_CHARACTER_WARP,sizeof FR_SIG_CHARACTER_WARP))goto reject;
    if(!frMapped(base+FR_PLAYER_VTABLE,86*8,VM_PROT_READ) ||
       frPtr((void *)(base+FR_PLAYER_VTABLE),70*8)!=base+FR_LEGACY_SLOT70 ||
       frPtr((void *)(base+FR_PLAYER_VTABLE),85*8)!=base+FR_PLAYER_WARP_RVA ||
       !frMapped(base+FR_ATTACK_VTABLE,13*8,VM_PROT_READ) ||
       frPtr((void *)(base+FR_ATTACK_VTABLE),12*8)!=base+FR_ATTACK_ENTER_RVA)goto reject;
    FRChainView v={.nativePost=base+FR_PLAYER_POST_RVA,.slotAddress=base+FR_PLAYER_VTABLE+69*8,
        .profilesVerified=true,.slotWritable=true};
    v.slotValue=frPtr((void *)v.slotAddress,0);
    reason=3;if(!frCompanions(&v))goto reject;
    FRChainPlan plan=FRPlanHookChain(v);reason=4;
    if(plan.state==FR_CHAIN_WAIT)goto retry;
    if(plan.state!=FR_CHAIN_READY)goto reject;
    frPatchCount=0;reason=5;
#define FR_UI_HOOK(OFF,RVA,ORIGINAL,CALLBACK) do { ORIGINAL=(void *)(base+(RVA)); \
    if(!frAddPatch(base+FR_UI_VTABLE+(OFF),base+(RVA),(uintptr_t)(CALLBACK)))goto reject; } while(0)
    FR_UI_HOOK(0x500,0xe283fc,frOriginalUiEnter,frUiEnter);
    FR_UI_HOOK(0x510,0xe28818,frOriginalUiLeave,frUiLeave);
    FR_UI_HOOK(0x300,0xe26834,frOriginalUiUpdate,frUiUpdate);
    FR_UI_HOOK(0x2e0,0xe267d8,frOriginalUiUnload,frUiUnload);
    FR_UI_HOOK(0x000,0xe256c0,frOriginalUiDtor,frUiDtor);
    FR_UI_HOOK(0x008,0xe25748,frOriginalUiDelete,frUiDelete);
    FR_UI_HOOK(0x2a8,0xe26614,frOriginalUiReload,frUiReload);
#undef FR_UI_HOOK
#define FR_ITEM_HOOK(OFF,RVA,ORIGINAL,CALLBACK) do { ORIGINAL=(void *)(base+(RVA)); \
    if(!frAddPatch(base+FR_ITEM_VTABLE+(OFF),base+(RVA),(uintptr_t)(CALLBACK)))goto reject; } while(0)
    FR_ITEM_HOOK(0x38,0xd661e0,frOriginalItemRefresh,frItemRefresh);
    FR_ITEM_HOOK(0x68,0xd663f8,frOriginalItemEnter,frItemEnter);
    FR_ITEM_HOOK(0x30,0xd6615c,frOriginalItemUpdate,frItemUpdate);
#undef FR_ITEM_HOOK
    if(!frAddPatch(plan.cell,plan.expected,(uintptr_t)frPost))goto reject;
    frBase=base;frOriginalTick=(void *)plan.original;
    frGetCharacter=(void *)(base+FR_GET_CHARACTER_RVA);frSetVelocity=(void *)(base+FR_SET_VELOCITY_RVA);
    frQueueWarp=(void *)(base+FR_QUEUED_WARP_RVA);frAiChangeIndex=(void *)(base+0x1537200);
    frRuneGet=(void *)(base+0xb33da8);frUiMapSlots=(void *)(base+0xe28070);
    frRuneSet=(void *)(base+0xb33d6c);frUiDisplayRune=(void *)(base+0xe25a18);
    frListOpen=(void *)(base+0xd665a4);
    frSetText=(void *)(base+0xf61770);
    frItemIndex=(void *)(base+0xd68530);frLoadIcon=(void *)(base+0xe6ff78);frIconKind=(void *)(base+0xdd63e0);
    frUiResourceBegin=(void *)(base+0xe8a4a0);frUiResourceEnd=(void *)(base+0xe8a4b0);
    frBindBlueFlame(base);
    reason=7;
    for(unsigned i=0;i<frPatchCount;i++) {
        FRPatch p=frPatches[i];uintptr_t expect=p.expected;
        if(!atomic_compare_exchange_strong((_Atomic(uintptr_t) *)p.cell,&expect,p.replacement)) {
            while(i) {FRPatch old=frPatches[--i];expect=old.replacement;
                atomic_compare_exchange_strong((_Atomic(uintptr_t) *)old.cell,&expect,old.expected);}
            goto retry;
        }
    }
    frBindSwordBeam(base);
    atomic_store_explicit(&frEnabled,true,memory_order_release);
    atomic_store(&frPhase,2);atomic_store(&frInstallReason,100);return;
reject:atomic_store(&frInstallReason,reason);atomic_store(&frPhase,3);return;
retry:atomic_store(&frInstallReason,reason);atomic_store(&frPhase,0);
}
static void frLog(NSString *format,...) NS_FORMAT_FUNCTION(1,2);
static void frLog(NSString *format,...) {
    va_list args;va_start(args,format);NSString *s=[[NSString alloc] initWithFormat:format arguments:args];va_end(args);
    if(frFile){fprintf(frFile,"%s\n",s.UTF8String);fflush(frFile);}NSLog(@"%@",s);
}
static void frReport(void) {
    frLog(@"phase=%u install=%u bad_rva=0x%x frames=%llu rune=%d menu=%u block=%u event=%u serial=%u position=(%.3f,%.3f,%.3f) anchor=(%.3f,%.3f,%.3f) confirmed=%u held=0x%llx anchor_active=%u pending=%u ttl=%.2f action=0x%x fall_search=%u/%u L_edges=%u last_L_rune=%d last_L_block=%u menu_builds=%u vanilla_rows=%u ui_rows=%u focus_rune=%u item_visits=%u custom_draws=%u icon_requests=%u icon_status=%u flame_ready=%u flame_live=%u flame_status=%u flame_bad_rva=0x%x flame_attempts=%u flame_emits=%u flame_starts=%u flame_stops=%u flame_stale=%u flame_key=%u",
        atomic_load(&frPhase),atomic_load(&frInstallReason),atomic_load(&frFailedRVA),
        (unsigned long long)atomic_load(&frFrames),atomic_load(&frSelectedRune),atomic_load(&frMenuOpen),
        atomic_load(&frBlockReason),atomic_load(&frLastEvent),atomic_load(&frEventSerial),
        atomic_load(frPublishedPos),atomic_load(frPublishedPos+1),atomic_load(frPublishedPos+2),
        atomic_load(frPublishedAnchor),atomic_load(frPublishedAnchor+1),atomic_load(frPublishedAnchor+2),
        atomic_load(&frQueueProof),
        (unsigned long long)atomic_load(&frHeldLast),atomic_load(&frAnchorActive),
        atomic_load(&frPendingActive),(double)atomic_load(&frRemainingNS)/1e9,
        atomic_load(&frActionRVA),atomic_load(&frPathVisited),atomic_load(&frPathDepth),
        atomic_load(&frLPresses),atomic_load(&frPressRune),atomic_load(&frPressBlock),
        atomic_load(&frMenuBuilds),atomic_load(&frVanillaRows),atomic_load(&frMenuRows),
        atomic_load(&frFocusRune),atomic_load(&frItemVisits),atomic_load(&frCustomDraws),
        atomic_load(&frIconRequests),atomic_load(&frIconStatus),
        atomic_load(&frBlueReady),atomic_load(&frBlueLive),atomic_load(&frBlueStatus),
        atomic_load(&frBlueBadRVA),atomic_load(&frBlueAttempts),atomic_load(&frBlueEmits),
        atomic_load(&frBlueStarts),atomic_load(&frBlueStops),atomic_load(&frBlueStale),atomic_load(&frBlueKey));
    uint64_t selection=atomic_load(&frSelectionState);
    frLog(@"selection_wanted=%u selection_pending=%u selection_busy=%u rune_reloads=%u rune_restores=%u rune_restore_failures=%u last_loaded_rune=%d beam_ready=%u beam_status=%u beam_bad_rva=0x%x beam_actor_vt=0x%x beam_active=%u beam_enters=%u beam_calcs=%u beam_leaves=%u beam_seen=%u beam_rejected=%u beam_chases=%u beam_marks=%u beam_pos=(%.2f,%.2f,%.2f)",
        !!(selection&FR_SEL_WANT),!!(selection&FR_SEL_PENDING),!!(selection&FR_SEL_BUSY),
        atomic_load(&frRuneReloads),atomic_load(&frRuneRestores),atomic_load(&frRuneRestoreFailures),
        atomic_load(&frRuneLoaded),
        atomic_load(&frBeamReady),atomic_load(&frBeamStatus),atomic_load(&frBeamBadRVA),
        atomic_load(&frBeamActorVt),atomic_load(&frBeamActivePub),
        atomic_load(&frBeamEnters),atomic_load(&frBeamCalcs),atomic_load(&frBeamLeaves),
        atomic_load(&frBeamSeen),atomic_load(&frBeamRejected),
        atomic_load(&frBeamChases),atomic_load(&frBeamMarks),
        atomic_load(frBeamPublishedPos),atomic_load(frBeamPublishedPos+1),atomic_load(frBeamPublishedPos+2));
}
__attribute__((constructor)) static void frLoad(void) {
    @autoreleasepool {
        if(![NSBundle.mainBundle.bundleIdentifier hasPrefix:@"org.nxnative.01007ef00011e000"])return;
        atomic_store(&frForeground,true);atomic_store(&frWorldEpoch,1);atomic_store(&frSelectedRune,-1);
        frActiveObserver=[NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification *n){(void)n;atomic_store(&frForeground,true);}];
        frInactiveObserver=[NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil usingBlock:^(NSNotification *n){(void)n;atomic_store(&frForeground,false);}];
        frLogQueue=dispatch_queue_create("org.nxnative.FlyingRaijin.log",DISPATCH_QUEUE_SERIAL);
        dispatch_async(frLogQueue,^{@autoreleasepool {
            NSURL *documents=[[NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] firstObject];
            NSURL *log=[documents URLByAppendingPathComponent:@"BotWFlyingRaijin.log"];
            frFile=fopen(log.path.fileSystemRepresentation,"a");
            frLog(@"[BotWFlyingRaijin] sword-beam-linkage 0.7.1 loaded %@",NSDate.date);
            frLog(@"New native rune ID 8 / 飞雷神; fresh L only when selected. Radius 200.0; TTL 60s. Allowed during traversal, melee attacks (PlayerAttack with clean Fall leave), flurry rush and bullet-time. Teleports use original queued warp and readback. No fabricated input, no _fill call, no slot 70 hook.");
            frLog(@"Sword Beam linkage (Scheme C, vanilla full-heart R throw): hooks PlayerBeam ActionBase vtable 0x1c8dc18 slots 12/14/20 (enter_=0xa44330, leave_, calc; RW data only). Mid-flight L chase-warps to beam (pullback <=1.35m + 0.30m Y) and marks departure as retreat anchor; beam impact/leave places blue-flame anchor at safe landing point. beam_status: 0=unbound 1=code-unmapped 2=vtable-unwritable 3=slot-mismatch 4=cas-retry 5=ready.");
            frLog(@"events: 1=placed 2=queued 3=swap-confirmed 4=rune-list-appended 5=beam-anchor-placed 101=anchor-commit-failed 102=Fall-transition-failed 103=queue-rejected; 20+reason=cancel 30+reason=expiry. phase: 0=waiting 1=installing 2=installed 3=refused.");
            frLog(@"block: 0=allowed 1=background 2=rune-wheel-open 3=no-normal-AI 4=timing-gap 5=not-traversal-or-attack 8=foreign-warp. Close the rune wheel, release L and press again; first L stores coordinates, subsequent L requests return.");
            frLog(@"UI uses the existing Obj_Camera stock icon for ID8. Restored capture-part adapters; no FS hooks or custom texture. ui_rows should equal vanilla_rows+1. icon_status=3 means request issued, not GPU-rendered confirmation.");
            frLog(@"Session selection survives map fast-travel, shrine warps, and saved-rune reloads even when overworld warps bypass UI unload/reload. Only explicit rune-wheel choices clear ID8. Restoration uses the native runtime setter; save-data values are not modified.");
            frLog(@"Optional native Chemical_BlueFire visual follows the logical anchor. No fire actor, heat/damage component or collision body. Visual failures never clear/accept/reject a coordinate mark or teleport. flame_status: 0=no-mark 1=no-user 2=user-not-ready 3=resource-disabled 4=emit-failed 5=handle-live 7=deferred 10=visual-ABI-mismatch. A live handle does not prove visible GPU output.");
            frSetup();frLog(@"%@",frBoot);
            frTimer=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,frLogQueue);
            dispatch_source_set_timer(frTimer,DISPATCH_TIME_NOW,100*NSEC_PER_MSEC,10*NSEC_PER_MSEC);
            __block unsigned reports=0,lastSerial=0,lastPress=0;
            dispatch_source_set_event_handler(frTimer,^{@autoreleasepool {
                if(frModuleArray && atomic_load(&frPhase)==0)frTryInstall();
                unsigned serial=atomic_load(&frEventSerial),press=atomic_load(&frLPresses);
                if(++reports%20==0 || serial!=lastSerial || press!=lastPress)frReport();
                lastSerial=serial;lastPress=press;
            }});dispatch_resume(frTimer);
        }});
    }
}
