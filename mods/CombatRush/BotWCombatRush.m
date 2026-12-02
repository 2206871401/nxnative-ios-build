// Experimental, build-specific engine patch for the user-supplied DmIOS.
// Changes only writable function pointers and native player state in memory.
// Lightning TCR Flurry Rush (v0.11):
//  1) Smooth multi-frame high-speed QueueWarp dash (110..250ms ease-out with
//     live target homing) instead of an abrupt 1-frame teleport,
//  2) Tighter un-clamped radius+1.05m staging + vanilla PlayerCutAfterJust
//     finish so Hit #1 connects cleanly on Moblins without clipping Lynels,
//  3) Midair ZR+Y -> landing auto-TCR trigger alongside ground ZL+Y+B -> Y.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach/mach.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdarg.h>
#include <time.h>
#include <math.h>
#include "CombatCore.h"
#include "EarlyExit.h"
#include "BuildProfile.h"
#include "BlinkCore.h"
#include "AirTcrCore.h"

#define BR_NORMAL_VTABLE 0x1cd60a0u
#define BR_RUSH_VTABLE 0x1cca9d0u
#define BR_NORMAL_LEAVE 0xcb4684u
#define BR_CALC_SLOT 32u
#define BR_WHOLE_SLOT 20u
#define BR_LEAVE_SLOT 14u
#define BR_MIN_MODULE_SIZE 0x1f24000u
#define BR_EVENT_MAX 256u
#include "../UpstreamHostABI.h"
#define BR_MODULE_STRIDE UPSTREAM_MODULE_STRIDE
#define BR_MODULE_BASE_OFF UPSTREAM_MODULE_BASE_OFF
#define BR_MODULE_SIZE_OFF UPSTREAM_MODULE_SIZE_OFF
#define BR_MODULE_CAPACITY UPSTREAM_MODULE_CAPACITY
#define BR_PLAYER_VTABLE 0x1cd7bb8u
#define BR_PLAYER_POST_SLOT 69u

typedef struct { const char *name;void *fn;const char *why;const char *to; } BREntry;
_Static_assert(sizeof(BREntry)==UPSTREAM_HLE_FORCE_SIZE,"upstream DmIOS hle_force_ent ABI");
typedef struct { uintptr_t lo,hi; } BRRange;
typedef struct { int64_t sample;uint64_t buttons;int32_t lx,ly,rx,ry;uint32_t attributes,pad; } BRPad;
_Static_assert(sizeof(BRPad)==0x28,"inspected DmIOS NpadState ABI");
_Static_assert(offsetof(BRPad,buttons)==8,"inspected buttons ABI");
_Static_assert(ATOMIC_LLONG_LOCK_FREE==2,"64-bit atomics required");
typedef int (*BRHistoryFn)(BRPad *,int,const uint32_t *);
typedef void (*BRStateFn)(BRPad *,const uint32_t *);
static BRHistoryFn brHistory[3];static BRStateFn brSingle[3];
static _Atomic(uint64_t) brButtons,brFresh,brPadCalls,brFrames;
static _Atomic(uint64_t) brPlayerPosts,brOwnedStarts,brOwnedStops,brRushAttempts;
static _Atomic(uint64_t) brManualSlowExits,brAirTcrTriggers;
static _Atomic(uintptr_t) brEffectSnapshot,brChildSnapshot;
static _Atomic(unsigned) brEffectIdSnapshot,brPlayerFlagsSnapshot;
static _Atomic(bool) brEffectValidSnapshot;
static _Atomic(float) brRushDistanceSnapshot,brASDistanceSnapshot;
static _Atomic(bool) brRangeAppliedSnapshot;
static _Atomic(float) brBlinkBefore[3],brBlinkTarget[3],brBlinkDestination[3],brBlinkActual[3];
static _Atomic(float) brBlinkOffset,brBlinkGap;
static _Atomic(unsigned) brBlinkReason,brDashStepsSnapshot,brDashMsSnapshot;
static _Atomic(bool) brBlinkApplied,brBlinkMove;
static _Atomic(uintptr_t) brActorSnapshot;
static _Atomic(float) brTimerSnapshot;
static _Atomic(uintptr_t) brLinkUnitSnapshot;
static _Atomic(unsigned) brLinkIdSnapshot,brLinkFlagsSnapshot;
static _Atomic(bool) brLinkValidSnapshot,brEngineSlowSnapshot;
static _Atomic(uint64_t) brLinkValidFrames;
static _Atomic(uintptr_t) brSourceUnitSnapshot;
static _Atomic(unsigned) brSourceIdSnapshot,brChosenSource;
static _Atomic(bool) brSourceValidSnapshot;
static _Atomic(uintptr_t) brCacheUnitSnapshot;
static _Atomic(unsigned) brCacheIdSnapshot,brGuideSnapshot,brReadyFlagSnapshot;
static _Atomic(bool) brCacheValidSnapshot;
static _Atomic(bool) brGuideAccepted;
static _Atomic(unsigned) brPhase,brEvents;
static _Atomic(unsigned) brInstallReason,brFailedRVA,brInstallAttempts;
static _Atomic(int) brRegistryCount;
static _Atomic(uintptr_t) brRegistryBase,brRegistrySize;
static _Atomic(bool) brForeground;
// In THIS executable _g_mod is module_t[8], not a module_t* variable.
// The original _module_of uses ADRP+ADD to its address, then fields +0x10/+0x18,
// and advances by 0xf0. Its exact code is checked during setup.
static void *brModuleArray;
static int *brModuleCount;
static uintptr_t brBase;
static void (*brOriginalCalc)(void *),(*brOriginalLeave)(void *);
static void (*brOriginalWholeCalc)(void *);
static void (*brOriginalPlayerPost)(void *);
static void (*brOriginalRushEnter)(void *),(*brOriginalRushCalc)(void *),(*brOriginalRushLeave)(void *);
static float (*brNativeRushDistance)(void *);
static bool (*brNativeASFloat)(float,void *,unsigned,unsigned);
static bool (*brNativeBindActor)(const void *,void *);
static const BRMatrix34 *(*brNativeHandleMatrix)(void *);
static float (*brNativeHandleOffset)(void *);
static void (*brNativeReleaseActor)(void *);
static void (*brNativeQueueWarp)(void *,const BRMatrix34 *);
static void (*brNativeClear)(void *);
static bool (*brNativeLinkValid)(const void *);
static bool (*brNativeSlowTest)(void);
static void *(*brNativeTargetSource)(void *);
static void (*brNativeLinkAssign)(void *,const void *);
static void (*brNativeReadyEffect)(unsigned);
static void (*brNativeAttention)(void *,const void *);
static bool (*brNativePublishGuide)(unsigned);
typedef struct { uintptr_t unit;uint32_t id;uint8_t strong,pad[3]; } BRWeakLink;
_Static_assert(sizeof(BRWeakLink)==16,"native weak-link layout");
static BRWeakLink brSavedLink={0,UINT32_MAX,0,{0,0,0}};
static void *brSavedActor;
static bool brHaveSaved,brLeaving;
static struct { void *actor;bool active,previousFlag;uint32_t previousGuide; } brReady;
static void (*brNativeChange)(void *,const char *,void *);
static void (*brNativeAiChange)(void *,const char *,void *);
static BRCore brCore;
static BRAirTcr brAirTcr;
static struct {
    void *actor,*action;BRMark mark;BRBlinkPlan blink;
    BRVec3 dashStart;
    uint64_t dashStartNs,dashDurationNs;
    bool active,entered,blinkApplied,pending,finalQueued,ownsSlow;
    unsigned observeFrames,pendingFrames,dashSteps;
} brDash;
static BREarlyExit brEarlyExit;
static dispatch_queue_t brQueue;
static dispatch_source_t brLogTimer;
static FILE *brFile;
static id brActiveToken,brInactiveToken;
typedef struct {
    _Atomic(unsigned) commit,code,linkId,linkFlags,sourceId,chosenSource,cacheId,guide,readyFlag;
    _Atomic(uint64_t) at,buttons;
    _Atomic(uintptr_t) linkUnit,sourceUnit,cacheUnit;
    _Atomic(bool) linkValid,engineSlow,sourceValid,cacheValid,guideAccepted,rangeApplied;
    _Atomic(float) slowTimer,distance,asDistance;
    _Atomic(float) blinkBefore[3],blinkTarget[3],blinkDestination[3],blinkActual[3];
    _Atomic(float) blinkOffset,blinkGap;
    _Atomic(unsigned) blinkReason,dashSteps,dashMs;
    _Atomic(bool) blinkApplied,blinkMove;
} BREvent;
static BREvent brEvent[BR_EVENT_MAX];
static void *brLinkActor;
static bool brLinkSeenBefore,brLinkWasValid;
static BRMark brLastLink;

static uint64_t brNow(void) {
    struct timespec ts;clock_gettime(CLOCK_MONOTONIC,&ts);
    return (uint64_t)ts.tv_sec*UINT64_C(1000000000)+(uint64_t)ts.tv_nsec;
}
static bool brInside(uintptr_t p,size_t n,BRRange r) {return p>=r.lo && p<=r.hi && n<=r.hi-p;}
static bool brMapped(uintptr_t p,size_t n,vm_prot_t need) {
    if (!p || n>UINTPTR_MAX-p) return false;
    vm_address_t start=(vm_address_t)p;vm_size_t bytes=0;
    vm_region_basic_info_data_64_t info;mach_msg_type_number_t count=VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object=MACH_PORT_NULL;
    kern_return_t rc=vm_region_64(mach_task_self(),&start,&bytes,VM_REGION_BASIC_INFO_64,
                                   (vm_region_info_t)&info,&count,&object);
    if (object!=MACH_PORT_NULL) mach_port_deallocate(mach_task_self(),object);
    return rc==KERN_SUCCESS && start<=p && p-start<=bytes && n<=bytes-(p-start)
           && (info.protection&need)==need;
}
static void brEventPush(unsigned code) {
    unsigned n=atomic_fetch_add_explicit(&brEvents,1,memory_order_relaxed);
    if(n>=BR_EVENT_MAX)return;
    atomic_store(&brEvent[n].code,code);atomic_store(&brEvent[n].at,brNow());
    atomic_store(&brEvent[n].buttons,atomic_load(&brButtons));
    atomic_store(&brEvent[n].linkUnit,atomic_load(&brLinkUnitSnapshot));
    atomic_store(&brEvent[n].linkId,atomic_load(&brLinkIdSnapshot));
    atomic_store(&brEvent[n].linkFlags,atomic_load(&brLinkFlagsSnapshot));
    atomic_store(&brEvent[n].linkValid,atomic_load(&brLinkValidSnapshot));
    atomic_store(&brEvent[n].sourceUnit,atomic_load(&brSourceUnitSnapshot));
    atomic_store(&brEvent[n].sourceId,atomic_load(&brSourceIdSnapshot));
    atomic_store(&brEvent[n].sourceValid,atomic_load(&brSourceValidSnapshot));
    atomic_store(&brEvent[n].chosenSource,atomic_load(&brChosenSource));
    atomic_store(&brEvent[n].cacheUnit,atomic_load(&brCacheUnitSnapshot));
    atomic_store(&brEvent[n].cacheId,atomic_load(&brCacheIdSnapshot));
    atomic_store(&brEvent[n].cacheValid,atomic_load(&brCacheValidSnapshot));
    atomic_store(&brEvent[n].guide,atomic_load(&brGuideSnapshot));
    atomic_store(&brEvent[n].readyFlag,atomic_load(&brReadyFlagSnapshot));
    atomic_store(&brEvent[n].guideAccepted,atomic_load(&brGuideAccepted));
    atomic_store(&brEvent[n].distance,atomic_load(&brRushDistanceSnapshot));
    atomic_store(&brEvent[n].asDistance,atomic_load(&brASDistanceSnapshot));
    atomic_store(&brEvent[n].rangeApplied,atomic_load(&brRangeAppliedSnapshot));
    for(unsigned j=0;j<3;j++) {
        atomic_store(&brEvent[n].blinkBefore[j],atomic_load(&brBlinkBefore[j]));
        atomic_store(&brEvent[n].blinkTarget[j],atomic_load(&brBlinkTarget[j]));
        atomic_store(&brEvent[n].blinkDestination[j],atomic_load(&brBlinkDestination[j]));
        atomic_store(&brEvent[n].blinkActual[j],atomic_load(&brBlinkActual[j]));
    }
    atomic_store(&brEvent[n].blinkOffset,atomic_load(&brBlinkOffset));
    atomic_store(&brEvent[n].blinkGap,atomic_load(&brBlinkGap));
    atomic_store(&brEvent[n].blinkReason,atomic_load(&brBlinkReason));
    atomic_store(&brEvent[n].dashSteps,atomic_load(&brDashStepsSnapshot));
    atomic_store(&brEvent[n].dashMs,atomic_load(&brDashMsSnapshot));
    atomic_store(&brEvent[n].blinkApplied,atomic_load(&brBlinkApplied));
    atomic_store(&brEvent[n].blinkMove,atomic_load(&brBlinkMove));
    atomic_store(&brEvent[n].slowTimer,atomic_load(&brTimerSnapshot));
    atomic_store(&brEvent[n].engineSlow,brNativeSlowTest?brNativeSlowTest():false);
    atomic_store_explicit(&brEvent[n].commit,n+1,memory_order_release);
}
static uintptr_t brPtr(const void *p,size_t off) {uintptr_t v;memcpy(&v,(const uint8_t *)p+off,sizeof v);return v;}
static uint32_t brU32(const void *p,size_t off) {uint32_t v;memcpy(&v,(const uint8_t *)p+off,sizeof v);return v;}
static uint16_t brU16(const void *p,size_t off) {uint16_t v;memcpy(&v,(const uint8_t *)p+off,sizeof v);return v;}
static float brFloat(const void *p,size_t off) {float v;memcpy(&v,(const uint8_t *)p+off,sizeof v);return v;}
static void brSetFloat(void *p,size_t off,float v) {memcpy((uint8_t *)p+off,&v,sizeof v);}
static void brSetU32(void *p,size_t off,uint32_t v) {memcpy((uint8_t *)p+off,&v,sizeof v);}
static void *brActor(void *normal) {return (void *)brPtr(normal,8);}
static void brStopReady(void *normal,bool handoff);
static void brObserveBlink(void *actor);
static const BRMark *brPinnedMark(void *actor) {
    if(brDash.active && brDash.actor==actor)return &brDash.mark;
    if(brCore.armed && brCore.actor==actor && brCore.hadMark)return &brCore.mark;
    return NULL;
}
static void brResetSaved(void) {
    // This record is always weak: native assignment never grants strong ownership.
    memset(&brSavedLink,0,sizeof brSavedLink);brSavedLink.id=UINT32_MAX;
    brSavedActor=NULL;brHaveSaved=false;
    atomic_store(&brRangeAppliedSnapshot,false);
    atomic_store(&brCacheValidSnapshot,false);atomic_store(&brCacheUnitSnapshot,0);
    atomic_store(&brCacheIdSnapshot,UINT32_MAX);
}
static bool brSavedValid(void *actor) {
    if(!brHaveSaved || brSavedActor!=actor)return false;
    uintptr_t unit=brSavedLink.unit;
    bool valid=unit && brMapped(unit+0x40,0x10,VM_PROT_READ);
    if(valid) {
        uintptr_t proc=brPtr((void *)unit,0x48);
        valid=proc && brMapped(proc+100,1,VM_PROT_READ) && brNativeLinkValid(&brSavedLink);
    }
    if(!valid){brResetSaved();brEventPush(BR_CACHE_INVALID);return false;}
    atomic_store(&brCacheValidSnapshot,true);return true;
}
static void brRemember(void *actor,const void *active) {
    if(!brNativeLinkValid(active))return;
    const BRMark *pin=brPinnedMark(actor);
    if(pin && (pin->unit!=brPtr(active,0) || pin->id!=brU32(active,8)))return;
    bool changed=!brHaveSaved || brSavedActor!=actor || brSavedLink.unit!=brPtr(active,0)
                 || brSavedLink.id!=brU32(active,8);
    if(brSavedActor!=actor)brResetSaved();
    brNativeLinkAssign(&brSavedLink,active);brSavedActor=actor;brHaveSaved=true;
    atomic_store(&brCacheUnitSnapshot,brSavedLink.unit);atomic_store(&brCacheIdSnapshot,brSavedLink.id);
    atomic_store(&brCacheValidSnapshot,true);
    if(changed)brEventPush(BR_MARK_CACHED);
}

// Native Ai layout was verified from this binary, not copied from another version.
static void *brChildWithVtable(void *ai,uintptr_t vt) {
    uint32_t count=brU32(ai,0x28);uintptr_t children=brPtr(ai,0x30);
    if (!count || count>256 || !brMapped(children,(size_t)count*8,VM_PROT_READ)) return NULL;
    for(uint32_t i=0;i<count;i++) {
        void *child=(void *)brPtr((void *)children,(size_t)i*8);
        if (brMapped((uintptr_t)child,0x38,VM_PROT_READ) && brPtr(child,0)==vt
            && brActor(child)==brActor(ai)) return child;
    }
    return NULL;
}
static void *brCurrentChild(void *ai) {
    uint32_t count=brU32(ai,0x28);uint16_t index=brU16(ai,0x1c);
    if (index==UINT16_MAX || index>=count || count>256)return NULL;
    return (void *)brPtr((void *)brPtr(ai,0x30),(size_t)index*8);
}
static const void *brSourceLink(void *actor) {
    // Exact source path used by native 0xcec378 before it fills player+0x1280:
    // 0xbd4f60(actor), then the returned component's virtual getter at +0x120.
    // No ZL attention query and no fabricated target.
    void *component=brNativeTargetSource(actor);
    if(!component)return NULL;
    uintptr_t method=brPtr((void *)brPtr(component,0),0x120);
    if(!method)return NULL;
    return ((const void *(*)(void *))method)(component);
}
static bool brMarkEquals(const void *link,const BRMark *mark) {
    return brPtr(link,0)==mark->unit && brU32(link,8)==mark->id;
}
static bool brTargetActor(void *actor,BRMark *mark) {
    const uint8_t *link=(const uint8_t *)actor+0x1280;
    if(brSavedActor && brSavedActor!=actor)brResetSaved();
    if(brDash.active && brDash.actor!=actor)brDash.active=false;
    if(brReady.active && brReady.actor!=actor) {
        // An old actor may already be gone. Drop ownership without touching it.
        brReady.active=false;brReady.actor=NULL;atomic_store(&brGuideAccepted,false);
    }
    // This is the link read by native PlayerCutAfterJust. Its correspondence
    // to the user's persisted TCR mark is still being checked on the device.
    // Record raw fields too: "invalid" alone must not be treated as proof that
    // the user failed to mark an enemy.
    bool valid=brNativeLinkValid(link);
    atomic_store(&brLinkUnitSnapshot,brPtr(link,0));atomic_store(&brLinkIdSnapshot,brU32(link,8));
    atomic_store(&brLinkFlagsSnapshot,link[12]);atomic_store(&brLinkValidSnapshot,valid);
    if(valid)brRemember(actor,link);
    bool cached=brSavedValid(actor);
    const void *source=brSourceLink(actor);
    bool sourceValid=source && brNativeLinkValid(source);
    atomic_store(&brSourceUnitSnapshot,source?brPtr(source,0):0);
    atomic_store(&brSourceIdSnapshot,source?brU32(source,8):UINT32_MAX);
    atomic_store(&brSourceValidSnapshot,sourceValid);
    // Guard/damage contacts can expose the very source used by native cec378
    // for just one frame, without ever populating the active rush link. Retain
    // that native identity immediately, including outside PlayerNormal. During
    // an armed request, never replace an already retained mark with a new hit.
    if(!valid && sourceValid && (!brCore.armed || !cached)) {
        brRemember(actor,source);cached=brSavedValid(actor);
    }
    // A pending/running rush pins its stored identity, regardless of a later
    // lock-on/active link. Do not redirect the skill toward a closer actor.
    const BRMark *pin=brPinnedMark(actor);
    const void *chosen=NULL;unsigned chosenSource=0;
    if(pin) {
        if(cached && brMarkEquals(&brSavedLink,pin)){chosen=&brSavedLink;chosenSource=3;}
        else if(valid && brMarkEquals(link,pin)){chosen=link;chosenSource=1;}
    } else if(valid){chosen=link;chosenSource=1;}
    else if(cached){chosen=&brSavedLink;chosenSource=3;}
    else if(sourceValid){chosen=source;chosenSource=2;}
    atomic_store(&brChosenSource,chosenSource);
    if(!chosen){memset(mark,0,sizeof *mark);return false;}
    mark->unit=brPtr(chosen,0);mark->id=brU32(chosen,8);return true;
}
static bool brTarget(void *normal,BRMark *mark) {
    return brTargetActor(brActor(normal),mark);
}
static void brPlayerPost(void *actor) {
    (void)atomic_load_explicit(&brPhase,memory_order_acquire);
    BRMark mark={0};
    // A player can be in damage/guard actions when a transient mark is written.
    // Observe both boundaries of the original player callback; it still runs
    // exactly once and remains the sole owner of cd29c4's slow/effect update.
    (void)brTargetActor(actor,&mark);
    brOriginalPlayerPost(actor);
    (void)brTargetActor(actor,&mark);
    brObserveBlink(actor);
    atomic_fetch_add(&brPlayerPosts,1);
}
static void brSnapshot(void *normal,bool frame) {
    void *actor=brActor(normal);BRMark mark={0};bool valid=brTarget(normal,&mark);
    atomic_store(&brActorSnapshot,(uintptr_t)actor);
    atomic_store(&brTimerSnapshot,brFloat(actor,0x1d74));
    atomic_store(&brGuideSnapshot,brU32(actor,0x1cb0));
    atomic_store(&brReadyFlagSnapshot,brU32(actor,0xc4c)&0x100u);
    atomic_store(&brEngineSlowSnapshot,brNativeSlowTest());
    atomic_store(&brPlayerFlagsSnapshot,brU32(actor,0xc40));
    void *child=brCurrentChild(normal);
    atomic_store(&brChildSnapshot,child?brPtr(child,0)-brBase:0);
    uintptr_t effect=brPtr((void *)brBase,0x1e33010u);
    unsigned effectId=brU32((void *)brBase,0x1e33018u);
    bool effectValid=effect && brMapped(effect+0x20,4,VM_PROT_READ)
        && brU32((void *)effect,0x20)==effectId;
    atomic_store(&brEffectSnapshot,effect);atomic_store(&brEffectIdSnapshot,effectId);
    atomic_store(&brEffectValidSnapshot,effectValid);
    if(!frame)return;
    if(valid)atomic_fetch_add(&brLinkValidFrames,1);
    if(brLinkActor!=actor){brLinkActor=actor;brLinkSeenBefore=false;}
    if(valid && (!brLinkSeenBefore || !brLinkWasValid || mark.unit!=brLastLink.unit || mark.id!=brLastLink.id))
        brEventPush(BR_LINK_SEEN);
    else if(brLinkSeenBefore && brLinkWasValid && !valid)brEventPush(BR_LINK_LOST);
    brLinkSeenBefore=true;brLinkWasValid=valid;brLastLink=mark;
}
static bool brCanRush(void *normal) {
    void *actor=brActor(normal);
    // A separate special attack has higher priority in the real PlayerAttack::enter.
    if (brU32(actor,0xc54)&0x200u)return false;
    void *attack=brChildWithVtable(normal,brBase+BR_ATTACK_VTABLE_RVA);
    return attack && brChildWithVtable(attack,brBase+BR_RUSH_VTABLE);
}
static bool brBeginSlow(void *normal) {
    void *actor=brActor(normal);float current=brFloat(actor,0x1d74);
    if (isfinite(current) && current>0.000001f)return false;
    // Same native timer triplet consumed by the game's player slow-state update.
    // A five-second real-time deadline also bounds this request in CombatCore.h.
    brSetFloat(actor,0x1d74,150.0f);brSetFloat(actor,0x1d78,150.0f);
    brSetFloat(actor,0x1d7c,-1.0f);
    atomic_fetch_add(&brOwnedStarts,1);
    // Do not call cd29c4 here. Original cd1ee8 calls it later in this frame.
    // Its start path invokes e7a110, which creates a NEW SlowEffect even if
    // one already exists and overwrites the sole cleanup handle. An extra
    // update before TimeMgr applies its pending scale can orphan an effect.
    atomic_store(&brTimerSnapshot,brFloat(actor,0x1d74));return true;
}
static bool brSlowAlive(void *normal) {
    float t=brFloat(brActor(normal),0x1d74);return isfinite(t) && t>0.000001f;
}
static void brClearSlow(void *normal) {
    void *actor=brActor(normal);void *active=(uint8_t *)actor+0x1280;
    if(brNativeLinkValid(active))brRemember(actor,active);
    if(!brCore.slowFinished)brStopReady(normal,false);
    brNativeClear(actor); // includes cbf0a0, which invalidates player+0x1280
    atomic_fetch_add(&brOwnedStops,1);
    atomic_store(&brTimerSnapshot,brFloat(actor,0x1d74));
    if(!brLeaving && brSavedValid(actor)) {
        brNativeLinkAssign(active,&brSavedLink);
        brEventPush(BR_MARK_RESTORED);
    }
}
static bool brEnsureTarget(void *normal,const BRMark *expected) {
    void *actor=brActor(normal);void *active=(uint8_t *)actor+0x1280;
    if(brNativeLinkValid(active) && brMarkEquals(active,expected))return true;
    const void *source=NULL;
    if(brSavedValid(actor) && brMarkEquals(&brSavedLink,expected))source=&brSavedLink;
    else source=brSourceLink(actor);
    if(!source || !brNativeLinkValid(source) || !brMarkEquals(source,expected))return false;
    brNativeLinkAssign(active,source);
    if(!brNativeLinkValid(active) || !brMarkEquals(active,expected))return false;
    brRemember(actor,active);
    BRMark snapshot={0};(void)brTarget(normal,&snapshot);brEventPush(BR_TARGET_TRANSFER);
    return true;
}
static void brStopReady(void *normal,bool handoff) {
    if(!brReady.active || brReady.actor!=brActor(normal))return;
    void *actor=brReady.actor;uint32_t flags=brU32(actor,0xc4c);
    brSetU32(actor,0xc4c,(flags&~0x100u)|((!handoff && brReady.previousFlag)?0x100u:0u));
    if(!handoff && brU32(actor,0x1cb0)==0x4e)brSetU32(actor,0x1cb0,brReady.previousGuide);
    brReady.active=false;
    atomic_store(&brGuideAccepted,false);
    atomic_store(&brGuideSnapshot,brU32(actor,0x1cb0));
    atomic_store(&brReadyFlagSnapshot,brU32(actor,0xc4c)&0x100u);
    brEventPush(BR_READY_EXIT);
}
static void brRefreshReady(void *normal) {
    void *actor=brActor(normal);
    if(!brCore.armed || brCore.actor!=actor || brLeaving) {
        brStopReady(normal,false);return;
    }
    BRMark mark={0};
    if(!brTarget(normal,&mark) || !brCanRush(normal)
       || (brCore.hadMark && (mark.unit!=brCore.mark.unit || mark.id!=brCore.mark.id))
       || !brEnsureTarget(normal,&mark)) {brStopReady(normal,false);return;}
    if(!brCore.hadMark){brCore.mark=mark;brCore.hadMark=true;}
    bool entering=!brReady.active;
    uint32_t guide=brU32(actor,0x1cb0),flags=brU32(actor,0xc4c);
    if(entering) {
        brReady.actor=actor;brReady.active=true;brReady.previousFlag=(flags&0x100u)!=0;
        brReady.previousGuide=guide;
    } else if(guide!=0x4e)brReady.previousGuide=guide;
    // Same native ready flag used by cd4774 and tested by PlayerBackJump::calc.
    // The action-guide value 0x4e is set by that native ready branch and by rush.
    brSetU32(actor,0xc4c,flags|0x100u);brSetU32(actor,0x1cb0,0x4e);
    uintptr_t singleton=brPtr((void *)brBase,0x1d68838u);
    void *attention=singleton?(void *)brPtr((void *)singleton,0):NULL;
    if(attention)brNativeAttention(attention,(uint8_t *)actor+0x1280);
    if(entering && !brReady.previousFlag)brNativeReadyEffect(1);
    // cd1ee8 publishes this very same field through e7ab40 and clears it.
    // Use the original publisher, too, so the original HUD owns the cue.
    atomic_store(&brGuideAccepted,brNativePublishGuide(0x4e));
    atomic_store(&brGuideSnapshot,0x4e);atomic_store(&brReadyFlagSnapshot,0x100);
    if(entering)brEventPush(BR_READY_ENTER);
}
static bool brRestoreDashTarget(void *action) {
    void *actor=brActor(action);
    if(!brDash.active || brDash.action!=action || brDash.actor!=actor
       || !brSavedValid(actor) || !brMarkEquals(&brSavedLink,&brDash.mark))return false;
    void *active=(uint8_t *)actor+0x1280;
    if(!brNativeLinkValid(active) || !brMarkEquals(active,&brDash.mark))
        brNativeLinkAssign(active,&brSavedLink);
    return brNativeLinkValid(active) && brMarkEquals(active,&brDash.mark);
}
static BRVec3 brPlayerPosition(void *actor) {
    return (BRVec3){brFloat(actor,0x1770),brFloat(actor,0x1774),brFloat(actor,0x1778)};
}
static void brStoreVec(_Atomic(float) out[3],BRVec3 p) {
    atomic_store(&out[0],p.x);atomic_store(&out[1],p.y);atomic_store(&out[2],p.z);
}
static unsigned brNormalSurface(void *normal) {
    void *child=brCurrentChild(normal);
    if(!child || !brMapped((uintptr_t)child,8,VM_PROT_READ))return BR_SURFACE_OTHER;
    uintptr_t vt=brPtr(child,0);
    if(vt<brBase)return BR_SURFACE_OTHER;
    uintptr_t rva=vt-brBase;
    switch(rva) {
        case 0x1cccc30u: // PlayerFall
        case 0x1cd3c28u: // PlayerTwiceJump
        case 0x1cd0230u: // PlayerParashawlGlide
        case 0x1cce9c8u: // PlayerJump
        case 0x1cd1580u: // PlayerSideStep
        case 0x1cc9b88u: // PlayerBackJump
            return BR_SURFACE_AIR;
        case 0x1cd4088u: // PlayerWait
        case 0x1ccfff8u: // PlayerMove
        case 0x1ccf4d0u: // PlayerLand
        case 0x1cd1e40u: // PlayerSlideLand
        case 0x1cc9a70u: // PlayerAtnWait
        case 0x1cc9958u: // PlayerAtnMove
        case 0x1cd1698u: // PlayerSideStepLand
        case 0x1cc9ca0u: // PlayerBackJumpLand
            return BR_SURFACE_GROUND;
        default:
            return BR_SURFACE_OTHER;
    }
}
static bool brQueryLivePlan(void *actor,const BRMark *expected,BRVec3 referenceStart,BRBlinkPlan *plan) {
    if(!brSavedValid(actor) || !brMarkEquals(&brSavedLink,expected))return false;
    uint64_t handle[3]={0,0,0};
    bool bound=brNativeBindActor(&brSavedLink,handle),ok=false;
    if(bound && brPtr(handle,8) && brPtr(handle,8)!=(uintptr_t)actor) {
        const BRMatrix34 *mtx=brNativeHandleMatrix(handle);
        if(brMapped((uintptr_t)mtx,sizeof *mtx,VM_PROT_READ)) {
            BRMatrix34 target;memcpy(&target,mtx,sizeof target);
            BRVec3 pos={target.v[3],target.v[7],target.v[11]};
            float offset=brNativeHandleOffset(handle);
            ok=brPlanBlink(plan,referenceStart,pos,offset);
        }
    }
    brNativeReleaseActor(handle);
    return ok;
}
static bool brPrepareBlink(void *actor,const BRMark *expected,BRBlinkPlan *plan) {
    atomic_store(&brBlinkApplied,false);atomic_store(&brBlinkMove,false);
    atomic_store(&brBlinkOffset,0.0f);atomic_store(&brBlinkGap,0.0f);
    atomic_store(&brDashStepsSnapshot,0);atomic_store(&brDashMsSnapshot,0);
    atomic_store(&brBlinkReason,1);
    if(!brSavedValid(actor) || !brMarkEquals(&brSavedLink,expected))return false;
    if(!brQueryLivePlan(actor,expected,brPlayerPosition(actor),plan)) {
        atomic_store(&brBlinkReason,2);return false;
    }
    uintptr_t vt=brPtr(actor,0);
    if(!brMapped(vt+85u*8u,8,VM_PROT_READ)
       || brPtr((void *)vt,85u*8u)!=brBase+BR_PLAYER_WARP_RVA) {
        atomic_store(&brBlinkReason,3);return false;
    }
    brStoreVec(brBlinkBefore,plan->before);brStoreVec(brBlinkTarget,plan->target);
    brStoreVec(brBlinkDestination,plan->destination);brStoreVec(brBlinkActual,plan->before);
    atomic_store(&brBlinkOffset,plan->offset);atomic_store(&brBlinkGap,plan->gap);
    atomic_store(&brBlinkMove,plan->move);atomic_store(&brBlinkReason,0);
    return true;
}
static bool brAtBlinkPoint(void *actor,const BRBlinkPlan *plan) {
    BRVec3 actual=brPlayerPosition(actor);brStoreVec(brBlinkActual,actual);
    if(!brFiniteVec(actual))return false;
    if(!plan->move)return brVecDistance(actual,plan->destination)<0.25f;
    float horiz=hypotf(actual.x-plan->destination.x,actual.z-plan->destination.z);
    float vert=fabsf(actual.y-plan->destination.y);
    float dist=brVecDistance(actual,plan->destination);
    // Reject warp no-ops (when travel>=0.50m, dist < travel*0.5 rejects
    // actual==before) while allowing normal Havok slope ground-snap.
    float maxDist=plan->travel>=0.50f?plan->travel*0.5f:0.75f;
    bool ok=horiz<0.75f && vert<1.25f && dist<maxDist;
    if(ok) {
        BRVec3 root={brFloat(actor,0x3a4),brFloat(actor,0x3b4),brFloat(actor,0x3c4)};
        ok=brFiniteVec(root) && brVecDistance(root,actual)<0.35f;
    }
    return ok;
}
static bool brApplyBlink(void *action) {
    if(!brRestoreDashTarget(action)){atomic_store(&brBlinkReason,1);return false;}
    if(brDash.blinkApplied)return true;
    // cd3564 has consumed our native queued warp in the game's own movement
    // phase. Verify the result here, before starting vanilla PlayerCutAfterJust.
    bool ok=brAtBlinkPoint(brActor(action),&brDash.blink);
    atomic_store(&brBlinkApplied,ok);atomic_store(&brBlinkReason,ok?0u:4u);
    brDash.blinkApplied=ok;brDash.observeFrames=ok?3u:0u;
    brEventPush(ok?BR_BLINK_APPLIED:BR_BLINK_REFUSED);
    return ok;
}
static void brObserveBlink(void *actor) {
    if(!brDash.active || brDash.actor!=actor || !brDash.observeFrames)return;
    brStoreVec(brBlinkActual,brPlayerPosition(actor));
    if(brDash.observeFrames==3 || brDash.observeFrames==1)brEventPush(BR_BLINK_OBSERVED);
    brDash.observeFrames--;
}
static bool brReadASDistance(void *actor,float *value) {
    uintptr_t as=brPtr(actor,0x560);
    if(!brMapped(as+0xe0,0x21,VM_PROT_READ))return false;
    int index=*(const int8_t *)(as+0x100);
    if(index<0)return false;
    if((unsigned)index>=brU32((void *)as,0xe0))index=0;
    uintptr_t at=brPtr((void *)as,0xe8)+(unsigned)index*8u;
    if(!brMapped(at,4,VM_PROT_READ))return false;
    *value=brFloat((void *)at,0);return true;
}
static void brPollEarlyExit(void *actor) {
    if(!brDash.active || brDash.actor!=actor)return;
    uint64_t now=brNow(),fresh=atomic_load_explicit(&brFresh,memory_order_acquire);
    uint64_t buttons=atomic_load_explicit(&brButtons,memory_order_relaxed);
    bool input=atomic_load(&brForeground) && fresh && now>=fresh
        && now-fresh<UINT64_C(350000000);
    (void)brExitPoll(&brEarlyExit,buttons,input);
}
static void brEndRushSlow(void *action) {
    if(!brDash.active || !brDash.entered || brDash.action!=action
        || brDash.actor!=brActor(action) || !brEarlyExit.requested)return;
    void *actor=brDash.actor;
    if(brEarlyExit.applied && brFloat(actor,0x1d74)<=0.000001f
        && !(brU32(actor,0xc40)&0xe000u))return;
    // The verified native cleanup resets all three time categories, timer
    // fields and SlowEffect. Merely zeroing a timer can leave a visual effect.
    brNativeClear(actor);
    (void)brRestoreDashTarget(action); // cleanup may invalidate player+1280
    if(!brEarlyExit.applied) {
        brEarlyExit.applied=true;atomic_fetch_add(&brManualSlowExits,1);
        atomic_store(&brTimerSnapshot,brFloat(actor,0x1d74));
        brEventPush(BR_MANUAL_SLOW_EXIT);
    }
}
static void brRushEnter(void *action) {
    bool owned=brDash.active && brDash.action==action && brDash.actor==brActor(action);
    if(!owned)brAirTcrDisarm(&brAirTcr);
    // Verify committed QueueWarp staging position and ensure player+0x1280 points
    // to the pinned mark BEFORE vanilla PlayerCutAfterJust::enter_ runs.
    if(owned)(void)brApplyBlink(action);
    brOriginalRushEnter(action);
    if(!owned)return;
    brDash.entered=true;
    // Old child leave and animation entry can clear or replace state after the
    // parent request. Bind the pinned mark at the actual native rush boundary.
    // Do NOT force CutJustRush here: let vanilla PlayerCutAfterJust run its own
    // final ~1.05m approach lunge, collision stop, and opening strike so Hit #1
    // connects cleanly on Moblins and matches vanilla TCR Flurry Rush positioning.
    bool restored=brRestoreDashTarget(action),applied=false;
    float distance=0,stored=0;
    if(restored) {
        distance=brNativeRushDistance(action);
        if(isfinite(distance) && distance>0) {
            applied=brNativeASFloat(distance,(void *)brPtr(brActor(action),0x560),0x10,0)
                && brReadASDistance(brActor(action),&stored)
                && fabsf(stored-distance)<=fmaxf(0.001f,fabsf(distance)*0.0001f);
        }
    }
    atomic_store(&brRushDistanceSnapshot,distance);atomic_store(&brASDistanceSnapshot,stored);
    atomic_store(&brRangeAppliedSnapshot,applied);
    brEventPush(applied?BR_RANGE_SET:BR_RANGE_UNAVAILABLE);
    // A B edge during the lightning dash is honored at actual rush entry too.
    brEndRushSlow(action);
}
static void brRushCalc(void *action) {
    if(brDash.active && brDash.entered && brDash.action==action
        && brDash.actor==brActor(action)) {
        brPollEarlyExit(brDash.actor);brEndRushSlow(action);
    }
    if(brDash.active && brDash.action==action)(void)brRestoreDashTarget(action);
    brOriginalRushCalc(action);
    // Native animation branches may update timers. A manual exit stays in
    // force for this owned rush only, without forcing an animation transition.
    brEndRushSlow(action);
}
static void brRushLeave(void *action) {
    bool owned=brDash.active && brDash.entered && brDash.action==action && brDash.actor==brActor(action);
    brOriginalRushLeave(action);
    if(!owned)return;
    // The native rush has its own timer. End its effect on its own leave, while
    // preserving the weak mark for a later activation; never restart the timer.
    void *actor=brDash.actor;brNativeClear(actor);
    if(brSavedValid(actor) && brMarkEquals(&brSavedLink,&brDash.mark))
        brNativeLinkAssign((uint8_t *)actor+0x1280,&brSavedLink);
    brDash.active=false;brEventPush(BR_RUSH_ENDED);
}
static bool brSelectRush(void *normal) {
    void *actor=brActor(normal),*rush=brDash.action;
    void *attack=brChildWithVtable(normal,brBase+BR_ATTACK_VTABLE_RVA);
    if(!attack || !brEnsureTarget(normal,&brDash.mark)){brDash.active=false;return false;}
    uint32_t old=brU32(actor,0xc40);
    brSetU32(actor,0xc40,old|0x200u);
    brNativeChange(normal,(const char *)(brBase+0x15d0d27u),NULL);
    if(brCurrentChild(normal)==attack && (brCurrentChild(attack)!=rush || !brDash.entered)) {
        uint32_t flags=brU32(actor,0xc40);
        brSetU32(actor,0xc40,flags&~0x200u);
        brNativeAiChange(attack,(const char *)(brBase+0x15edb30u),NULL);
    }
    bool ok=brCurrentChild(normal)==attack && brCurrentChild(attack)==rush
        && brDash.entered && brDash.blinkApplied;
    if(!ok) {
        uint32_t flags=brU32(actor,0xc40);
        brSetU32(actor,0xc40,(flags&~0x200u)|(old&0x200u));
        brDash.active=false;
    }
    return ok;
}
static void brAbortPendingDash(void *normal,unsigned reason) {
    brDash.pending=false;brDash.active=false;brDash.finalQueued=false;
    if(brDash.ownsSlow){brClearSlow(normal);brDash.ownsSlow=false;}
    atomic_store(&brBlinkReason,reason);
    brEventPush(BR_BLINK_REFUSED);
}
static unsigned brRush(void *normal,const BRMark *expected) {
    atomic_fetch_add(&brRushAttempts,1);
    void *actor=brActor(normal);
    void *attack=brChildWithVtable(normal,brBase+BR_ATTACK_VTABLE_RVA);
    if(!attack)return BR_REQUEST_FAILED;
    void *rush=brChildWithVtable(attack,brBase+BR_RUSH_VTABLE);
    if(!rush || !brEnsureTarget(normal,expected))return BR_REQUEST_FAILED;
    BRBlinkPlan plan={0};
    if(!brPrepareBlink(actor,expected,&plan)){brEventPush(BR_BLINK_REFUSED);return BR_REQUEST_FAILED;}
    brStopReady(normal,true);
    brDash.actor=actor;brDash.action=rush;brDash.mark=*expected;brDash.blink=plan;
    brDash.dashStart=plan.before;
    brDash.dashStartNs=brNow();
    brDash.dashDurationNs=brDashDurationNs(plan.travel);
    brExitReset(&brEarlyExit,atomic_load_explicit(&brButtons,memory_order_relaxed));
    brDash.active=true;brDash.entered=false;brDash.blinkApplied=false;
    brDash.pending=plan.move;brDash.finalQueued=false;brDash.ownsSlow=false;
    brDash.pendingFrames=0;brDash.observeFrames=0;brDash.dashSteps=0;
    atomic_store(&brRangeAppliedSnapshot,false);
    if(plan.move) {
        // Keep owned slow-mo alive during the 110..250ms high-speed dash so
        // world time stays slowed with trails; cleared right before CutAfterJust.
        brDash.ownsSlow=brCore.ownsSlow;brCore.ownsSlow=false;
        BRMatrix34 stepTransform;BRVec3 stepPos;
        if(!brPlanDashStep(&stepTransform,&stepPos,brDash.dashStart,&brDash.blink,0.08f)) {
            stepTransform=brDash.blink.transform;brDash.finalQueued=true;
        }
        brDash.dashSteps=1;
        atomic_store(&brDashStepsSnapshot,1);
        atomic_store(&brDashMsSnapshot,(unsigned)(brDash.dashDurationNs/UINT64_C(1000000)));
        brNativeQueueWarp(actor,&stepTransform);
        return BR_REQUEST_PENDING;
    }
    if(brCore.ownsSlow) {
        brClearSlow(normal);brCore.ownsSlow=false;
        if(!brEnsureTarget(normal,expected)){brDash.active=false;return BR_REQUEST_FAILED;}
    }
    return brSelectRush(normal)?BR_REQUEST_EXECUTED:BR_REQUEST_FAILED;
}
static void brAdvanceQueued(void *normal,bool input,uint64_t now) {
    void *actor=brActor(normal);
    if(!input || !brSavedValid(actor) || !brMarkEquals(&brSavedLink,&brDash.mark)) {
        brAbortPendingDash(normal,input?1u:6u);return;
    }
    if(!brCanRush(normal)) {
        brAbortPendingDash(normal,6u);return;
    }
    if(!brDash.finalQueued) {
        // Homing-track the enemy's live position across every dash step.
        BRBlinkPlan live={0};
        if(brQueryLivePlan(actor,&brDash.mark,brDash.dashStart,&live) && live.move) {
            brDash.blink=live;
            brStoreVec(brBlinkTarget,live.target);
            brStoreVec(brBlinkDestination,live.destination);
            atomic_store(&brBlinkOffset,live.offset);
            atomic_store(&brBlinkGap,live.gap);
        }
        uint64_t elapsed=now>=brDash.dashStartNs?now-brDash.dashStartNs:0;
        float t=brDash.dashDurationNs?(float)elapsed/(float)brDash.dashDurationNs:1.0f;
        if(t>=1.0f || brDash.dashSteps>=24) {
            t=1.0f;brDash.finalQueued=true;brDash.pendingFrames=0;
        }
        BRMatrix34 stepTransform;BRVec3 stepPos;
        if(!brPlanDashStep(&stepTransform,&stepPos,brDash.dashStart,&brDash.blink,t)) {
            stepTransform=brDash.blink.transform;brDash.finalQueued=true;brDash.pendingFrames=0;
        }
        brDash.dashSteps++;
        atomic_store(&brDashStepsSnapshot,brDash.dashSteps);
        atomic_store(&brDashMsSnapshot,(unsigned)(elapsed/UINT64_C(1000000)));
        brNativeQueueWarp(actor,&stepTransform);
        return;
    }
    if(brAtBlinkPoint(actor,&brDash.blink)) {
        brDash.pending=false;brDash.finalQueued=false;
        if(brDash.ownsSlow) {
            brClearSlow(normal);brDash.ownsSlow=false;
            if(!brEnsureTarget(normal,&brDash.mark)) {
                brDash.active=false;brEventPush(BR_RUSH_FAILED);return;
            }
        }
        brEventPush(brSelectRush(normal)?BR_RUSH:BR_RUSH_FAILED);return;
    }
    if(++brDash.pendingFrames>=8) {
        brAbortPendingDash(normal,5u);
    }
}
static const BROps brOps={brTarget,brCanRush,brBeginSlow,brSlowAlive,brClearSlow,brRush,brEventPush};

static void brCalc(void *normal) {
    (void)atomic_load_explicit(&brPhase,memory_order_acquire);
    atomic_fetch_add_explicit(&brFrames,1,memory_order_relaxed);
    void *actor=brActor(normal);uint64_t now=brNow();
    brSnapshot(normal,false);
    uint64_t fresh=atomic_load_explicit(&brFresh,memory_order_acquire);
    uint64_t buttons=atomic_load_explicit(&brButtons,memory_order_relaxed);
    bool input=atomic_load(&brForeground) && fresh && now>=fresh && now-fresh<UINT64_C(350000000);
    brPollEarlyExit(actor);
    if(brDash.active && brDash.entered && brDash.actor==actor)brEndRushSlow(brDash.action);
    bool handled=false;
    if(brDash.active && brDash.pending && brDash.actor==actor) {
        brCore.previous=buttons;brAirTcr.previous=buttons;brAirTcrDisarm(&brAirTcr);
        brAdvanceQueued(normal,input,now);handled=true;
    } else if(brDash.active && brDash.entered && brDash.actor==actor) {
        // During this owned attack, a B exit must not turn held ZL+Y into a
        // new activation chord and immediately restart the timer we just ended.
        brCore.previous=buttons;brAirTcr.previous=buttons;brAirTcrDisarm(&brAirTcr);
        handled=false;
    } else {
        BRMark airMark={0};bool hasTarget=brTarget(normal,&airMark);
        unsigned airRes=brAirTcrStep(&brAirTcr,actor,buttons,now,input,
            brNormalSurface(normal),hasTarget,airMark.unit,airMark.id,brCanRush(normal));
        if(airRes==BR_AIR_TCR_ARM) {
            brEventPush(BR_AIR_TCR_ARMED);
        } else if(airRes==BR_AIR_TCR_FIRE) {
            if(brCore.armed) {
                if(brCore.ownsSlow){brClearSlow(normal);brCore.ownsSlow=false;}
                brCore.armed=false;brStopReady(normal,false);
            }
            unsigned res=brRush(normal,&airMark);
            if(res==BR_REQUEST_EXECUTED || res==BR_REQUEST_PENDING) {
                atomic_fetch_add(&brAirTcrTriggers,1);
                brEventPush(BR_AIR_TCR_LAND_RUSH);
                brEventPush(res==BR_REQUEST_PENDING?BR_REQUEST_QUEUED:BR_RUSH);
                brCore.previous=buttons;handled=true;
            } else brEventPush(BR_RUSH_FAILED);
        }
        if(!handled)handled=brStep(&brCore,&brOps,normal,actor,buttons,now,input);
    }
    if (!handled)brOriginalCalc(normal);
    brSnapshot(normal,true);
}
static void brLeave(void *normal) {
    (void)atomic_load_explicit(&brPhase,memory_order_acquire);
    brLeaving=true;brStopReady(normal,false);brAirTcrDisarm(&brAirTcr);
    if(brDash.active && brDash.pending && brDash.actor==brActor(normal)) {
        brAbortPendingDash(normal,6u);
    }
    if (brCore.actor==brActor(normal)) {
        brCancel(&brCore,&brOps,normal,BR_LEAVE);memset(&brCore,0,sizeof brCore);
    }
    brOriginalLeave(normal);
    // A weak native combat mark survives normal -> damage -> normal. Its
    // generation/liveness is revalidated on use; no actor is kept alive here.
    brLeaving=false;
}
static void brWholeCalc(void *normal) {
    (void)atomic_load_explicit(&brPhase,memory_order_acquire);
    brOriginalWholeCalc(normal);
    // A child action may overwrite the guide during Ai::calc. Publish ready
    // after that entire native subtree, rather than before the child runs.
    brRefreshReady(normal);brSnapshot(normal,false);
}

static bool brFingerprint(uintptr_t base,unsigned off,const unsigned char signature[32]) {
    atomic_store(&brFailedRVA,off);
    if(!brMapped(base+off,32,VM_PROT_READ|VM_PROT_EXECUTE)) {
        atomic_store(&brInstallReason,10);return false;
    }
    if(memcmp((void *)(base+off),signature,32)) {
        atomic_store(&brInstallReason,11);return false;
    }
    return true;
}
__attribute__((noinline)) static void brTryInstall(void) {
    unsigned expected=0;
    if (!atomic_compare_exchange_strong(&brPhase,&expected,1))return;
    atomic_fetch_add(&brInstallAttempts,1);
    void *arr=brModuleArray?*(void *const *)brModuleArray:NULL;
    int n=brModuleCount?*brModuleCount:0;atomic_store(&brRegistryCount,n);
    if (!arr || !brModuleCount || n<1) {atomic_store(&brInstallReason,1);goto retry;}
    if (n>(int)BR_MODULE_CAPACITY) {atomic_store(&brInstallReason,2);goto reject;}
    if (!brMapped((uintptr_t)arr,(size_t)n*BR_MODULE_STRIDE,VM_PROT_READ)) {
        atomic_store(&brInstallReason,3);goto reject;
    }
    void *module=NULL;
    for(int i=0;i<n;i++) {
        void *entry=(uint8_t *)arr+(size_t)i*BR_MODULE_STRIDE;
        if(!strncmp((const char *)entry,"main",16)) {
            if(module){atomic_store(&brInstallReason,4);goto reject;}
            module=entry;
        }
    }
    if(!module){atomic_store(&brInstallReason,5);goto retry;}
    uintptr_t base=brPtr(module,BR_MODULE_BASE_OFF),size=brPtr(module,BR_MODULE_SIZE_OFF);
    atomic_store(&brRegistryBase,base);atomic_store(&brRegistrySize,size);
    if(!base || !size){atomic_store(&brInstallReason,6);goto retry;}
    if(size<BR_MIN_MODULE_SIZE || size>0x40000000u || base>UINTPTR_MAX-size) {
        atomic_store(&brInstallReason,7);goto reject;
    }
    if (!brFingerprint(base,BR_NORMAL_CALC_RVA,BR_SIG_NORMAL_CALC)
        || !brFingerprint(base,BR_NORMAL_CHANGE_RVA,BR_SIG_NORMAL_CHANGE)
        || !brFingerprint(base,BR_SLOW_UPDATE_RVA,BR_SIG_SLOW_UPDATE)
        || !brFingerprint(base,BR_SLOW_CLEAR_RVA,BR_SIG_SLOW_CLEAR)
        || !brFingerprint(base,BR_LINK_VALID_RVA,BR_SIG_LINK_VALID)
        || !brFingerprint(base,BR_SLOW_TEST_RVA,BR_SIG_SLOW_TEST)
        || !brFingerprint(base,BR_TARGET_SOURCE_RVA,BR_SIG_TARGET_SOURCE)
        || !brFingerprint(base,BR_LINK_ASSIGN_RVA,BR_SIG_LINK_ASSIGN)
        || !brFingerprint(base,BR_WHOLE_CALC_RVA,BR_SIG_WHOLE_CALC)
        || !brFingerprint(base,BR_READY_EFFECT_RVA,BR_SIG_READY_EFFECT)
        || !brFingerprint(base,BR_ATTENTION_LINK_RVA,BR_SIG_ATTENTION_LINK)
        || !brFingerprint(base,BR_READY_NATIVE_CONTEXT_RVA,BR_SIG_READY_NATIVE_CONTEXT)
        || !brFingerprint(base,BR_PUBLISH_GUIDE_RVA,BR_SIG_PUBLISH_GUIDE)
        || !brFingerprint(base,BR_PLAYER_POST_RVA,BR_SIG_PLAYER_POST)
        || !brFingerprint(base,BR_AI_CHANGE_RVA,BR_SIG_AI_CHANGE)
        || !brFingerprint(base,BR_EFFECT_START_RVA,BR_SIG_EFFECT_START)
        || !brFingerprint(base,BR_EFFECT_END_RVA,BR_SIG_EFFECT_END)
        || !brFingerprint(base,BR_RUSH_CALC_RVA,BR_SIG_RUSH_CALC)
        || !brFingerprint(base,BR_RUSH_LEAVE_RVA,BR_SIG_RUSH_LEAVE)
        || !brFingerprint(base,BR_RUSH_DISTANCE_RVA,BR_SIG_RUSH_DISTANCE)
        || !brFingerprint(base,BR_AS_FLOAT_RVA,BR_SIG_AS_FLOAT)
        || !brFingerprint(base,BR_AS_GET_FLOAT_RVA,BR_SIG_AS_GET_FLOAT)
        || !brFingerprint(base,BR_PLAYER_WARP_RVA,BR_SIG_PLAYER_WARP)
        || !brFingerprint(base,BR_ACTOR_WARP_SYNC_RVA,BR_SIG_ACTOR_WARP_SYNC)
        || !brFingerprint(base,BR_CHARACTER_WARP_RVA,BR_SIG_CHARACTER_WARP)
        || !brFingerprint(base,BR_BIND_ACTOR_RVA,BR_SIG_BIND_ACTOR)
        || !brFingerprint(base,BR_HANDLE_MATRIX_RVA,BR_SIG_HANDLE_MATRIX)
        || !brFingerprint(base,BR_HANDLE_OFFSET_RVA,BR_SIG_HANDLE_OFFSET)
        || !brFingerprint(base,BR_RELEASE_ACTOR_RVA,BR_SIG_RELEASE_ACTOR)
        || !brFingerprint(base,BR_QUEUED_WARP_RVA,BR_SIG_QUEUED_WARP)
        || !brFingerprint(base,BR_AS_INT_RVA,BR_SIG_AS_INT)
        || !brFingerprint(base,BR_PLAY_AS_RVA,BR_SIG_PLAY_AS)
        || !brFingerprint(base,BR_ATTACK_ENTER_RVA,BR_SIG_ATTACK_ENTER)
        || !brFingerprint(base,BR_RUSH_ENTER_RVA,BR_SIG_RUSH_ENTER))goto reject;
    uintptr_t slot=base+BR_NORMAL_VTABLE+BR_CALC_SLOT*8u;
    uintptr_t leaveSlot=base+BR_NORMAL_VTABLE+BR_LEAVE_SLOT*8u;
    uintptr_t wholeSlot=base+BR_NORMAL_VTABLE+BR_WHOLE_SLOT*8u;
    uintptr_t playerPostSlot=base+BR_PLAYER_VTABLE+BR_PLAYER_POST_SLOT*8u;
    uintptr_t rushEnterSlot=base+BR_RUSH_VTABLE+12u*8u;
    uintptr_t rushCalcSlot=base+BR_RUSH_VTABLE+31u*8u;
    uintptr_t rushLeaveSlot=base+BR_RUSH_VTABLE+14u*8u;
    if(!brMapped(leaveSlot,slot-leaveSlot+8,VM_PROT_READ|VM_PROT_WRITE)
       || !brMapped(playerPostSlot,8,VM_PROT_READ|VM_PROT_WRITE)
       || !brMapped(rushEnterSlot,rushCalcSlot-rushEnterSlot+8,VM_PROT_READ|VM_PROT_WRITE)) {
        atomic_store(&brInstallReason,12);goto reject;
    }
    uintptr_t calc=brPtr((void *)slot,0),leave=brPtr((void *)leaveSlot,0);
    if(calc<base || leave<base) {
        atomic_store(&brInstallReason,13);goto retry;
    }
    if(calc!=base+BR_NORMAL_CALC_RVA || leave!=base+BR_NORMAL_LEAVE
       || brPtr((void *)wholeSlot,0)!=base+BR_WHOLE_CALC_RVA
       || brPtr((void *)playerPostSlot,0)!=base+BR_PLAYER_POST_RVA) {
        atomic_store(&brInstallReason,13);goto reject;
    }
    if (brPtr((void *)(base+BR_ATTACK_VTABLE_RVA),12*8)!=base+BR_ATTACK_ENTER_RVA
        || brPtr((void *)rushEnterSlot,0)!=base+BR_RUSH_ENTER_RVA
        || brPtr((void *)rushCalcSlot,0)!=base+BR_RUSH_CALC_RVA
        || brPtr((void *)rushLeaveSlot,0)!=base+BR_RUSH_LEAVE_RVA
        || brPtr((void *)(base+BR_PLAYER_VTABLE),85u*8u)!=base+BR_PLAYER_WARP_RVA) {
        atomic_store(&brInstallReason,14);goto reject;
    }
    brBase=base;brOriginalCalc=(void *)calc;brOriginalLeave=(void *)leave;
    brOriginalWholeCalc=(void *)(base+BR_WHOLE_CALC_RVA);
    brOriginalPlayerPost=(void *)(base+BR_PLAYER_POST_RVA);
    brNativeClear=(void *)(base+BR_SLOW_CLEAR_RVA);
    brNativeLinkValid=(void *)(base+BR_LINK_VALID_RVA);brNativeChange=(void *)(base+BR_NORMAL_CHANGE_RVA);
    brNativeSlowTest=(void *)(base+BR_SLOW_TEST_RVA);
    brNativeTargetSource=(void *)(base+BR_TARGET_SOURCE_RVA);
    brNativeLinkAssign=(void *)(base+BR_LINK_ASSIGN_RVA);
    brNativeReadyEffect=(void *)(base+BR_READY_EFFECT_RVA);
    brNativeAttention=(void *)(base+BR_ATTENTION_LINK_RVA);
    brNativePublishGuide=(void *)(base+BR_PUBLISH_GUIDE_RVA);
    brNativeAiChange=(void *)(base+BR_AI_CHANGE_RVA);
    brOriginalRushEnter=(void *)(base+BR_RUSH_ENTER_RVA);
    brOriginalRushCalc=(void *)(base+BR_RUSH_CALC_RVA);
    brOriginalRushLeave=(void *)(base+BR_RUSH_LEAVE_RVA);
    brNativeRushDistance=(void *)(base+BR_RUSH_DISTANCE_RVA);
    brNativeASFloat=(void *)(base+BR_AS_FLOAT_RVA);
    brNativeBindActor=(void *)(base+BR_BIND_ACTOR_RVA);
    brNativeHandleMatrix=(void *)(base+BR_HANDLE_MATRIX_RVA);
    brNativeHandleOffset=(void *)(base+BR_HANDLE_OFFSET_RVA);
    brNativeReleaseActor=(void *)(base+BR_RELEASE_ACTOR_RVA);
    brNativeQueueWarp=(void *)(base+BR_QUEUED_WARP_RVA);
    // Publish initialized callback context before exposing either vtable hook.
    atomic_store_explicit(&brPhase,2,memory_order_release);
    atomic_store_explicit((_Atomic(uintptr_t) *)leaveSlot,(uintptr_t)brLeave,memory_order_release);
    atomic_store_explicit((_Atomic(uintptr_t) *)slot,(uintptr_t)brCalc,memory_order_release);
    atomic_store_explicit((_Atomic(uintptr_t) *)wholeSlot,(uintptr_t)brWholeCalc,memory_order_release);
    atomic_store_explicit((_Atomic(uintptr_t) *)playerPostSlot,(uintptr_t)brPlayerPost,memory_order_release);
    atomic_store_explicit((_Atomic(uintptr_t) *)rushEnterSlot,(uintptr_t)brRushEnter,memory_order_release);
    atomic_store_explicit((_Atomic(uintptr_t) *)rushCalcSlot,(uintptr_t)brRushCalc,memory_order_release);
    atomic_store_explicit((_Atomic(uintptr_t) *)rushLeaveSlot,(uintptr_t)brRushLeave,memory_order_release);
    atomic_store(&brFailedRVA,0);atomic_store(&brInstallReason,100);
    return;
reject:
    atomic_store(&brPhase,3);return;
retry:
    atomic_store(&brPhase,0);
}
static void brObserve(const BRPad *pad,const uint32_t *id) {
    atomic_fetch_add_explicit(&brPadCalls,1,memory_order_relaxed);
    brTryInstall();
    if (!pad || !id || (*id!=0 && *id!=0x20) || !(pad->attributes&1))return;
    atomic_store_explicit(&brButtons,pad->buttons,memory_order_relaxed);
    atomic_store_explicit(&brFresh,brNow(),memory_order_release);
}
#define BR_INPUT_WRAPPERS(N) \
static int brHist##N(BRPad *p,int n,const uint32_t *id) { \
 int count=brHistory[N](p,n,id);if(count>0 && n>0)brObserve(p,id);return count;} \
static void brState##N(BRPad *p,const uint32_t *id) {brSingle[N](p,id);brObserve(p,id);}
BR_INPUT_WRAPPERS(0)
BR_INPUT_WRAPPERS(1)
BR_INPUT_WRAPPERS(2)

static NSString *brBoot;
static void brSetup(void) {
    const struct mach_header_64 *header=(const void *)_dyld_get_image_header(0);
    intptr_t slide=_dyld_get_image_vmaddr_slide(0);
    if (!header || header->magic!=MH_MAGIC_64 || header->cputype!=CPU_TYPE_ARM64
        || header->filetype!=MH_EXECUTE || header->ncmds>4096 || header->sizeofcmds>1024*1024) {
        brBoot=@"REFUSED: unsupported executable";return;
    }
    bool tableWritable=false;
    BRRange table={0},strings={0},code={0};uintptr_t linkedit=0;
    const struct symtab_command *symbols=NULL;
    const uint8_t *at=(const void *)(header+1),*end=at+header->sizeofcmds;
    for(uint32_t i=0;i<header->ncmds;i++) {
        if ((size_t)(end-at)<sizeof(struct load_command))goto malformed;
        const struct load_command *lc=(const void *)at;
        if (lc->cmdsize<8 || lc->cmdsize>(size_t)(end-at))goto malformed;
        if (lc->cmd==LC_SYMTAB && lc->cmdsize==sizeof(struct symtab_command))symbols=(const void *)at;
        if (lc->cmd==LC_SEGMENT_64) {
            if(lc->cmdsize<sizeof(struct segment_command_64))goto malformed;
            const struct segment_command_64 *seg=(const void *)at;
            if(sizeof *seg+(uint64_t)seg->nsects*sizeof(struct section_64)>lc->cmdsize)goto malformed;
            if(!strncmp(seg->segname,"__LINKEDIT",16))linkedit=(uintptr_t)(seg->vmaddr+(uint64_t)slide-seg->fileoff);
            const struct section_64 *s=(const void *)(seg+1);
            for(uint32_t j=0;j<seg->nsects;j++) {
                uintptr_t lo=(uintptr_t)(s[j].addr+(uint64_t)slide);
                if(s[j].size>UINTPTR_MAX-lo)goto malformed;
                BRRange r={lo,lo+(uintptr_t)s[j].size};
                if(!strncmp(seg->segname,"__TEXT",16) && !strncmp(s[j].sectname,"__text",16))code=r;
                if(!strncmp(seg->segname,"__TEXT",16) && !strncmp(s[j].sectname,"__cstring",16))strings=r;
                if(!strncmp(seg->segname,"__DATA",16) && !strncmp(s[j].sectname,"swforce",16)) {
                    table=r;tableWritable=(seg->initprot&VM_PROT_WRITE)!=0;
                }
            }
        }
        at+=lc->cmdsize;
    }
    if(!symbols || !linkedit || !table.lo || !tableWritable || !strings.lo || !code.lo) {
        brBoot=@"REFUSED: native host layout mismatch";return;
    }
    if(symbols->nsyms>1000000 || symbols->strsize>128*1024*1024u)goto malformed;
    const struct nlist_64 *ns=(const void *)(linkedit+symbols->symoff);
    const char *st=(const void *)(linkedit+symbols->stroff);
    if(!brMapped((uintptr_t)ns,(size_t)symbols->nsyms*sizeof *ns,VM_PROT_READ)
        || !brMapped((uintptr_t)st,symbols->strsize,VM_PROT_READ))goto malformed;
    for(uint32_t i=0;i<symbols->nsyms;i++) {
        uint32_t strx=ns[i].n_un.n_strx;
        if(!strx || strx>=symbols->strsize || (ns[i].n_type&N_STAB) || (ns[i].n_type&N_TYPE)!=N_SECT)continue;
        const char *s=st+strx;size_t left=symbols->strsize-strx;
        if(left>=7 && !memcmp(s,"_g_mod",7))brModuleArray=(void *)(uintptr_t)(ns[i].n_value+(uint64_t)slide);
        if(left>=8 && !memcmp(s,"_g_nmod",8))brModuleCount=(int *)(uintptr_t)(ns[i].n_value+(uint64_t)slide);
    }
    if(!brMapped((uintptr_t)brModuleArray,sizeof(void *),VM_PROT_READ)
        || !brMapped((uintptr_t)brModuleCount,4,VM_PROT_READ)) {
        brBoot=@"REFUSED: module registry symbols unavailable";return;
    }
    const char *names[6]={
        "_ZN2nn3hid13GetNpadStatesEPNS0_16NpadFullKeyStateEiRKj",
        "_ZN2nn3hid13GetNpadStatesEPNS0_17NpadHandheldStateEiRKj",
        "_ZN2nn3hid13GetNpadStatesEPNS0_16NpadJoyDualStateEiRKj",
        "_ZN2nn3hid12GetNpadStateEPNS0_16NpadFullKeyStateERKj",
        "_ZN2nn3hid12GetNpadStateEPNS0_17NpadHandheldStateERKj",
        "_ZN2nn3hid12GetNpadStateEPNS0_16NpadJoyDualStateERKj"};
    void *wrappers[6]={(void *)brHist0,(void *)brHist1,(void *)brHist2,
                        (void *)brState0,(void *)brState1,(void *)brState2};
    size_t bytes=table.hi-table.lo;
    if(!bytes || bytes%sizeof(BREntry) || bytes/sizeof(BREntry)>4096)goto malformed;
    BREntry *entries=(void *)table.lo,*found[6]={0};
    for(size_t i=0;i<bytes/sizeof(BREntry);i++) {
        uintptr_t p=(uintptr_t)entries[i].name;
        if(!brInside(p,1,strings))continue;
        size_t max=strings.hi-p;if(!memchr((const void *)p,0,max))goto malformed;
        for(unsigned j=0;j<6;j++)if(!strcmp(entries[i].name,names[j])) {
            if(found[j] || !brInside((uintptr_t)entries[i].fn,4,code))goto malformed;
            found[j]=&entries[i];
        }
    }
    for(unsigned j=0;j<6;j++)if(!found[j]) {
        brBoot=@"REFUSED: expected six named input readers unavailable";return;
    }
    for(unsigned j=0;j<3;j++) {brHistory[j]=(BRHistoryFn)found[j]->fn;brSingle[j]=(BRStateFn)found[j+3]->fn;}
    for(unsigned j=0;j<6;j++)atomic_store_explicit((_Atomic(void *) *)&found[j]->fn,wrappers[j],memory_order_release);
    brBoot=@"Input observers installed; originals run unchanged. Awaiting relocated main and verified writable PlayerNormal vtable.";
    return;
malformed:
    brBoot=@"REFUSED: malformed or incompatible Mach-O metadata";
}

static void brLog(NSString *format,...) NS_FORMAT_FUNCTION(1,2);
static void brLog(NSString *format,...) {
    va_list args;va_start(args,format);NSString *s=[[NSString alloc] initWithFormat:format arguments:args];va_end(args);
    NSLog(@"[BotWCombatRush] %@",s);
    if(brFile){fprintf(brFile,"%s\n",s.UTF8String?:"?");fflush(brFile);}
}
static const char *brEventName(unsigned code) {
    switch(code) {
        case BR_ARM:return "SLOW_REQUEST: ZL+Y+B observed; release activation Y/B before a fresh Y rush; ZL hold is optional";
        case BR_RUSH:return "RUSH: native PlayerAttack -> PlayerCutAfterJust transition verified";
        case BR_NO_TARGET:return "Y_RUSH_REFUSED: no valid active/cached/source target; slow request remains armed";
        case BR_NO_GRAPH:return "Y_RUSH_REFUSED: native rush graph or allowed state unavailable; slow request remains armed";
        case BR_CANCEL:return "CANCEL: B pressed, input stale, or app inactive";
        case BR_EXPIRED:return "END: five-second deadline; native cleanup requested";
        case BR_TARGET_CHANGED:return "END: saved rush link invalidated or changed";
        case BR_ENGINE_ENDED:return "END: native slow timer ended; owned cleanup completed";
        case BR_RUSH_FAILED:return "FAILED: native transition did not select expected rush child";
        case BR_LEAVE:return "END: native PlayerNormal state left";
        case BR_LINK_SEEN:return "NATIVE_TARGET_VALID: original active/source link identity observed";
        case BR_LINK_LOST:return "NATIVE_TARGET_INVALID: original active/source links no longer resolve";
        case BR_TARGET_TRANSFER:return "NATIVE_TARGET_TRANSFER: validated cached/source mark assigned for native ready/rush";
        case BR_READY_ENTER:return "NATIVE_READY_ENTER: original just-avoid flag, 0x4e action guide and attention-target path requested";
        case BR_READY_EXIT:return "NATIVE_READY_EXIT: owned ready state released";
        case BR_MARK_CACHED:return "MARK_CACHED: valid original active/contact target retained as a native weak link";
        case BR_MARK_RESTORED:return "MARK_RESTORED: original slow cleanup completed without losing the saved rush target";
        case BR_CACHE_INVALID:return "CACHE_INVALID: saved target unmapped, dead, or generation changed";
        case BR_SLOW_FINISHED:return "STORED_READY: owned slow ended; marked rush retained without requiring ZL or a positive slow timer";
        case BR_RANGE_SET:return "RUSH_DISTANCE_SET: native full target distance reapplied after native animation entry";
        case BR_RANGE_UNAVAILABLE:return "RUSH_DISTANCE_UNAVAILABLE: pinned target/distance or native AS float could not be verified";
        case BR_RUSH_ENDED:return "RUSH_ENDED: plugin-requested native action left; native effect cleanup completed";
        case BR_BLINK_APPLIED:return "BLINK_APPLIED: native synchronized player warp reached the stored target approach point";
        case BR_BLINK_REFUSED:return "BLINK_REFUSED: native target/pose/warp validation failed; inspect blink_reason";
        case BR_BLINK_OBSERVED:return "BLINK_OBSERVED: player position sampled after original player callback";
        case BR_REQUEST_QUEUED:return "BLINK_QUEUED: one Y request copied to native player warp queue; attack awaits actual position commit";
        case BR_STRIKE_REQUESTED:return "NATIVE_STRIKE_REQUESTED: arrived, original first CutJustRush slash requested without another Y edge";
        case BR_STRIKE_UNAVAILABLE:return "NATIVE_STRIKE_UNAVAILABLE: original AS first-strike parameter unavailable";
        case BR_MANUAL_SLOW_EXIT:return "B_EXIT_SLOW: fresh B edge ended owned rush slow time/effect through native cleanup; saved mark retained when valid";
        case BR_AIR_TCR_ARMED:return "AIR_TCR_ARMED: midair ZR+Y observed with stored mark; will lightning-rush automatically on landing";
        case BR_AIR_TCR_LAND_RUSH:return "AIR_TCR_LAND_RUSH: landed with armed midair TCR; starting high-speed lightning dash to marked enemy";
        default:return "unknown event";
    }
}
static const char *brReason(unsigned reason) {
    switch(reason) {
        case 0:return "not attempted";
        case 1:return "waiting for populated module array";
        case 2:return "module count exceeds inspected array capacity";
        case 3:return "module array is not readable";
        case 4:return "duplicate main modules";
        case 5:return "main name not present in module array";
        case 6:return "waiting for main base/size";
        case 7:return "main image size/layout mismatch";
        case 10:return "native code is not readable/executable";
        case 11:return "native code fingerprint mismatch";
        case 12:return "native vtable is not writable";
        case 13:return "PlayerNormal vtable is not the expected relocated table";
        case 14:return "attack/rush vtable layout mismatch";
        case 100:return "installed with fixed-array module lookup";
        default:return "unknown";
    }
}
static void brReport(void) {
    static unsigned lastPhase=UINT32_MAX,lastReason=UINT32_MAX,readEvent=0;static uint64_t reports=0;
    unsigned phase=atomic_load(&brPhase);
    if(phase!=lastPhase) {
        lastPhase=phase;
        brLog(@"engine_hook=%u (0=waiting, 1=installing, 2=installed, 3=version/layout rejected)",phase);
    }
    unsigned reason=atomic_load(&brInstallReason);
    if(reason!=lastReason) {
        lastReason=reason;
        brLog(@"install_reason=%u %s; attempts=%u module_count=%d registry=%p main_base=%p main_size=0x%llx failed_rva=0x%x",
              reason,brReason(reason),atomic_load(&brInstallAttempts),atomic_load(&brRegistryCount),
              brModuleArray,(void *)atomic_load(&brRegistryBase),
              (unsigned long long)atomic_load(&brRegistrySize),atomic_load(&brFailedRVA));
    }
    unsigned count=atomic_load(&brEvents);if(count>BR_EVENT_MAX)count=BR_EVENT_MAX;
    while(readEvent<count) {
        BREvent *e=&brEvent[readEvent];if(atomic_load_explicit(&e->commit,memory_order_acquire)!=readEvent+1)break;
        unsigned code=atomic_load(&e->code);
        brLog(@"event=%u t_ns=%llu buttons=0x%llx %s; link_unit=%p link_id=0x%x link_flags=0x%x link_valid=%u timer=%.3f engine_slow_test=%u source_unit=%p source_id=0x%x source_valid=%u chosen_source=%u cache_unit=%p cache_id=0x%x cache_valid=%u guide=0x%x ready_flag=0x%x guide_api_ok=%u native_distance=%.3f as_distance=%.3f distance_verified=%u",readEvent+1,
              (unsigned long long)atomic_load(&e->at),(unsigned long long)atomic_load(&e->buttons),
              brEventName(code),(void *)atomic_load(&e->linkUnit),
              atomic_load(&e->linkId),atomic_load(&e->linkFlags),(unsigned)atomic_load(&e->linkValid),
              (double)atomic_load(&e->slowTimer),(unsigned)atomic_load(&e->engineSlow),
              (void *)atomic_load(&e->sourceUnit),atomic_load(&e->sourceId),
              (unsigned)atomic_load(&e->sourceValid),atomic_load(&e->chosenSource),
              (void *)atomic_load(&e->cacheUnit),atomic_load(&e->cacheId),
              (unsigned)atomic_load(&e->cacheValid),atomic_load(&e->guide),atomic_load(&e->readyFlag),
              (unsigned)atomic_load(&e->guideAccepted),(double)atomic_load(&e->distance),
              (double)atomic_load(&e->asDistance),(unsigned)atomic_load(&e->rangeApplied));readEvent++;
        if(code==BR_BLINK_APPLIED || code==BR_BLINK_REFUSED || code==BR_BLINK_OBSERVED || code==BR_REQUEST_QUEUED) {
            brLog(@"blink: applied=%u move=%u blink_reason=%u steps=%u dash_ms=%u offset=%.3f gap=%.3f before=(%.3f,%.3f,%.3f) target=(%.3f,%.3f,%.3f) destination=(%.3f,%.3f,%.3f) actual=(%.3f,%.3f,%.3f)",
                (unsigned)atomic_load(&e->blinkApplied),(unsigned)atomic_load(&e->blinkMove),
                atomic_load(&e->blinkReason),atomic_load(&e->dashSteps),atomic_load(&e->dashMs),
                (double)atomic_load(&e->blinkOffset),(double)atomic_load(&e->blinkGap),
                (double)atomic_load(&e->blinkBefore[0]),(double)atomic_load(&e->blinkBefore[1]),(double)atomic_load(&e->blinkBefore[2]),
                (double)atomic_load(&e->blinkTarget[0]),(double)atomic_load(&e->blinkTarget[1]),(double)atomic_load(&e->blinkTarget[2]),
                (double)atomic_load(&e->blinkDestination[0]),(double)atomic_load(&e->blinkDestination[1]),(double)atomic_load(&e->blinkDestination[2]),
                (double)atomic_load(&e->blinkActual[0]),(double)atomic_load(&e->blinkActual[1]),(double)atomic_load(&e->blinkActual[2]));
        }
    }
    if(reports++%10==0) {
        brLog(@"input_reads=%llu normal_frames=%llu buttons=0x%llx actor=%p native_slow_timer=%.3f foreground=%u engine_slow_test=%u link_valid=%u link_unit=%p link_id=0x%x link_flags=0x%x target_valid_frames=%llu source_unit=%p source_id=0x%x source_valid=%u chosen_source=%u cache_unit=%p cache_id=0x%x cache_valid=%u guide=0x%x ready_flag=0x%x guide_api_ok=%u",
        (unsigned long long)atomic_load(&brPadCalls),(unsigned long long)atomic_load(&brFrames),
        (unsigned long long)atomic_load(&brButtons),(void *)atomic_load(&brActorSnapshot),
        (double)atomic_load(&brTimerSnapshot),(unsigned)atomic_load(&brForeground),
        (unsigned)atomic_load(&brEngineSlowSnapshot),(unsigned)atomic_load(&brLinkValidSnapshot),
        (void *)atomic_load(&brLinkUnitSnapshot),atomic_load(&brLinkIdSnapshot),atomic_load(&brLinkFlagsSnapshot),
        (unsigned long long)atomic_load(&brLinkValidFrames),(void *)atomic_load(&brSourceUnitSnapshot),
        atomic_load(&brSourceIdSnapshot),(unsigned)atomic_load(&brSourceValidSnapshot),atomic_load(&brChosenSource),
        (void *)atomic_load(&brCacheUnitSnapshot),atomic_load(&brCacheIdSnapshot),
        (unsigned)atomic_load(&brCacheValidSnapshot),atomic_load(&brGuideSnapshot),atomic_load(&brReadyFlagSnapshot),
        (unsigned)atomic_load(&brGuideAccepted));
        brLog(@"lifecycle: player_posts=%llu owned_starts=%llu owned_stops=%llu rush_attempts=%llu air_tcr_triggers=%llu player_flags=0x%x child_vtable_rva=0x%llx slow_effect=%p effect_id=0x%x effect_handle_valid=%u",
            (unsigned long long)atomic_load(&brPlayerPosts),(unsigned long long)atomic_load(&brOwnedStarts),
            (unsigned long long)atomic_load(&brOwnedStops),(unsigned long long)atomic_load(&brRushAttempts),
            (unsigned long long)atomic_load(&brAirTcrTriggers),
            atomic_load(&brPlayerFlagsSnapshot),(unsigned long long)atomic_load(&brChildSnapshot),
            (void *)atomic_load(&brEffectSnapshot),atomic_load(&brEffectIdSnapshot),
            (unsigned)atomic_load(&brEffectValidSnapshot));
        brLog(@"range: native_target_distance=%.3f native_as_distance=%.3f distance_verified=%u blink_offset=%.3f blink_gap=%.3f dash_steps=%u dash_ms=%u",
            (double)atomic_load(&brRushDistanceSnapshot),(double)atomic_load(&brASDistanceSnapshot),
            (unsigned)atomic_load(&brRangeAppliedSnapshot),
            (double)atomic_load(&brBlinkOffset),(double)atomic_load(&brBlinkGap),
            atomic_load(&brDashStepsSnapshot),atomic_load(&brDashMsSnapshot));
        brLog(@"manual_slow_exits=%llu; B exits owned rush slow/effect; activation chord is protected by the existing Y/B release handshake",
              (unsigned long long)atomic_load(&brManualSlowExits));
    }
}
__attribute__((constructor)) static void brLoad(void) {
    @autoreleasepool {
        (void)BR_SIG_HOST_MODULE_OF;
        if(![[NSBundle mainBundle].bundleIdentifier hasPrefix:@"org.nxnative.01007ef00011e000"])return;
        brSetup();
        if([brBoot hasPrefix:@"REFUSED:"])atomic_store(&brPhase,3);
        brQueue=dispatch_queue_create("org.botw.combatrush.log",DISPATCH_QUEUE_SERIAL);
        brActiveToken=[[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification *n){(void)n;atomic_store(&brForeground,true);}];
        brInactiveToken=[[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil usingBlock:^(NSNotification *n){(void)n;atomic_store(&brForeground,false);}];
        dispatch_async(dispatch_get_main_queue(),^{
            atomic_store(&brForeground,UIApplication.sharedApplication.applicationState==UIApplicationStateActive);
        });
        dispatch_async(brQueue,^{@autoreleasepool {
            NSString *documents=NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,NSUserDomainMask,YES).firstObject;
            if(documents){NSString *path=[documents stringByAppendingPathComponent:@"BotWCombatRush.log"];brFile=fopen(path.fileSystemRepresentation,"w");}
            brLog(@"loaded EXPERIMENTAL v0.11 (lightning TCR dash + midair ZR+Y landing rush + Moblin 1.05m staging); triggers=ZL+Y+B->Y or midair ZR+Y->land; fresh B exits owned rush slow/effect; target=BOTW 1.9.0 guest cd57b23fa4bbad65803d9788c01821ee");
            brLog(@"%@",brBoot);brLog(@"Triggers: (1) Ground/anytime: hold ZL, press Y+B, release Y/B, press Y. (2) Air TCR: with a stored mark, press ZR+Y in midair (B in air puts away bow without canceling); on landing Link automatically lightning-dashes (110..250ms ease-out with live homing) to nativeOffset+1.05m outside the enemy and enters vanilla PlayerCutAfterJust Flurry Rush.");
            brLogTimer=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,brQueue);
            dispatch_source_set_timer(brLogTimer,dispatch_time(DISPATCH_TIME_NOW,0),NSEC_PER_SEC,NSEC_PER_MSEC*50);
            dispatch_source_set_event_handler(brLogTimer,^{@autoreleasepool {brReport();}});dispatch_resume(brLogTimer);
        }});
    }
}
