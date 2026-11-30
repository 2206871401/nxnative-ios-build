// Build-specific stick-directed ground/air/shield dash for supplied DmIOS 1.9.0.
// Player::calcMaybe (slot 69) is the continuously observed update entry.
// With CombatRush v0.7/v0.8, extend its writable original-callback cell, so already
// cached copies of brPlayerPost also execute this hook. Native post runs once.
// Native CharacterController and active shield-body APIs own velocity.
// No coordinate writes or warps.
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
#include "SlideCore.h"
#include "BuildProfile.h"

#include "../UpstreamHostABI.h"
#define FS_MODULE_STRIDE UPSTREAM_MODULE_STRIDE
#define FS_MODULE_BASE_OFF UPSTREAM_MODULE_BASE_OFF
#define FS_MODULE_SIZE_OFF UPSTREAM_MODULE_SIZE_OFF
#define FS_MODULE_CAPACITY UPSTREAM_MODULE_CAPACITY
#define FS_MIN_MODULE_SIZE 0x1f24000u
#define FS_PLAYER_VTABLE 0x1cd7bb8u
#define FS_PLAYER_SLOT 69u
#define FS_NORMAL_VTABLE 0x1cd60a0u
#define FS_MOVE_VTABLE 0x1ccfff8u
#define FS_WAIT_VTABLE 0x1cd4088u
#define FS_EVENT_CAPACITY 1024u
#define FS_STANDARD_SURF_VTABLE 0x1cd1350u
typedef struct {uintptr_t lo,hi;} FSRange;
_Static_assert(ATOMIC_LLONG_LOCK_FREE==2,"atomic 64-bit publication required");
static uint64_t (*fsCheatsKeys)(void);
static void *fsModuleArray;
static int *fsModuleCount;
static uintptr_t fsBase;
static uintptr_t fsHookCell;
static void (*fsOriginalTick)(void *);
static void *(*fsGetCharacter)(void *);
static void (*fsGetVelocity)(void *,FSVec3 *);
static void (*fsSetVelocity)(void *,const FSVec3 *);
static void *(*fsGetGear)(void *);
static void (*fsGetBodyVelocity)(void *,FSVec3 *);
static void (*fsSetShieldVelocity)(void *,const FSVec3 *);
static FSCore fsCore;
static FSLaunchContext fsLaunchContext;
// Owned exclusively by the game's callback thread. Remember a surf-origin
// burst across a native jump/landing so its end cannot brake the shield.
static bool fsSurfSession;
static bool fsStandardSurfSession;
enum { FS_SHIELD_NONE, FS_SHIELD_READY, FS_SHIELD_NO_GEAR,
       FS_SHIELD_NO_HELPER, FS_SHIELD_DETACHED, FS_SHIELD_WRONG_CHARACTER,
       FS_SHIELD_BAD_BODY, FS_SHIELD_BAD_VELOCITY };
typedef struct { void *helper,*body[2]; FSVec3 velocity[2]; bool ready; } FSShield;
static _Atomic(unsigned) fsPhase,fsInstallReason,fsFailedRVA;
static _Atomic(bool) fsForeground;
static _Atomic(uint64_t) fsFrames,fsButtons,fsWrites,fsHostSource,fsPadSource;
static _Atomic(uint64_t) fsInputSamples,fsSampledButtons,fsSampleTime;
static _Atomic(uintptr_t) fsCompanionPost;
static _Atomic(unsigned) fsCompanionKind;
static _Atomic(uint64_t) fsLastCallback;
static _Atomic(unsigned) fsReason,fsEventCount;
static _Atomic(unsigned) fsLegacyFlag,fsSupportState;
static _Atomic(bool) fsAir;
static _Atomic(bool) fsSurf,fsSurfSessionSnapshot;
static _Atomic(uint64_t) fsFasterNativeFrames;
static _Atomic(unsigned) fsShieldState;
static _Atomic(uint64_t) fsShieldWrites,fsShieldFallbacks;
static _Atomic(float) fsShieldVelocityAfter[2][3];
static _Atomic(uintptr_t) fsAction;
static _Atomic(uintptr_t) fsActor;
static _Atomic(float) fsPosition[3],fsVelocity[3],fsSpeed,fsTravel;
static _Atomic(float) fsVelocityAfter[3];
static _Atomic(float) fsStickMagnitude,fsDirection[3];
static _Atomic(bool) fsVertical;
static _Atomic(uint64_t) fsDuration;
typedef struct {
    _Atomic(unsigned) commit,event,reason,shieldState;
    _Atomic(uint64_t) at,buttons,duration;
    _Atomic(uintptr_t) action;
    _Atomic(float) pos[3],velocity[3],speed,travel,direction[3],stickMagnitude;
} FSEvent;
static FSEvent fsEvents[FS_EVENT_CAPACITY];
static dispatch_queue_t fsQueue;
static dispatch_source_t fsTimer;
static dispatch_source_t fsInputTimer;
static FILE *fsFile;
static id fsActiveToken,fsInactiveToken;

static uint64_t fsNow(void) {
    struct timespec ts;clock_gettime(CLOCK_MONOTONIC,&ts);
    return (uint64_t)ts.tv_sec*UINT64_C(1000000000)+(uint64_t)ts.tv_nsec;
}
static uintptr_t fsPtr(const void *p,size_t off) {uintptr_t v;memcpy(&v,(const uint8_t *)p+off,sizeof v);return v;}
static uint32_t fsU32(const void *p,size_t off) {uint32_t v;memcpy(&v,(const uint8_t *)p+off,sizeof v);return v;}
static uint16_t fsU16(const void *p,size_t off) {uint16_t v;memcpy(&v,(const uint8_t *)p+off,sizeof v);return v;}
static float fsFloat(const void *p,size_t off) {float v;memcpy(&v,(const uint8_t *)p+off,sizeof v);return v;}
static bool fsInside(uintptr_t p,size_t n,FSRange r) {return p>=r.lo && p<=r.hi && n<=r.hi-p;}
static bool fsMapped(uintptr_t p,size_t n,vm_prot_t need) {
    if(!p || n>UINTPTR_MAX-p)return false;
    vm_address_t start=p;vm_size_t bytes=0;
    vm_region_basic_info_data_64_t info;mach_msg_type_number_t count=VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object=MACH_PORT_NULL;
    kern_return_t rc=vm_region_64(mach_task_self(),&start,&bytes,VM_REGION_BASIC_INFO_64,
                                (vm_region_info_t)&info,&count,&object);
    if(object!=MACH_PORT_NULL)mach_port_deallocate(mach_task_self(),object);
    return rc==KERN_SUCCESS && start<=p && p-start<=bytes && n<=bytes-(p-start)
        && (info.protection&need)==need;
}
static void *fsChild(void *ai,void *actor) {
    if(!fsMapped((uintptr_t)ai,0x38,VM_PROT_READ)||fsPtr(ai,8)!=(uintptr_t)actor)return NULL;
    unsigned n=fsU32(ai,0x28),index=fsU16(ai,0x1c);
    if(n>256 || index>=n)return NULL;
    uintptr_t array=fsPtr(ai,0x30);
    if(!fsMapped(array,(size_t)n*8,VM_PROT_READ))return NULL;
    return (void *)fsPtr((void *)array,index*8u);
}
static bool fsLocomotion(void *actor,bool *air,bool *surf) {
    // RootAi inherits Ai. Follow only the ACTIVE path, never dormant actions.
    void *ai=(void *)fsPtr(actor,0x558);
    for(unsigned i=0;i<12;i++) {
        if(!fsMapped((uintptr_t)ai,0x38,VM_PROT_READ)||fsPtr(ai,8)!=(uintptr_t)actor)return false;
        if(fsPtr(ai,0)==fsBase+FS_NORMAL_VTABLE) {
            void *child=fsChild(ai,actor);
            for(unsigned depth=0;depth<6;depth++) {
                if(!fsMapped((uintptr_t)child,0x20,VM_PROT_READ)
                    || fsPtr(child,8)!=(uintptr_t)actor)return false;
                uintptr_t vt=fsPtr(child,0);atomic_store(&fsAction,vt>=fsBase?vt-fsBase:0);
                for(unsigned j=0;j<sizeof FS_LOCOMOTION/sizeof FS_LOCOMOTION[0];j++)
                    if(vt==fsBase+FS_LOCOMOTION[j].vtable) {
                        *air=FS_LOCOMOTION[j].air;*surf=FS_LOCOMOTION[j].surf;return true;
                    }
                // Only Ai subclasses have the child-array layout. Do not read
                // Action parameters as an Ai array when following a jump wrapper.
                if(!fsMapped(vt+20*8,8,VM_PROT_READ)
                    || fsPtr((void *)vt,20*8)!=fsBase+0x1536ebcu)return false;
                child=fsChild(child,actor);
            }
            return false;
        }
        ai=fsChild(ai,actor);
    }
    return false;
}
static bool fsPoll(uint64_t *buttons) {
    // Passive, latch-free held button read via upstream DmIOS dm_cheats_keys().
    if(!fsCheatsKeys){*buttons=0;return false;}
    uint64_t mask=fsCheatsKeys()&UINT64_C(0xffff);
    atomic_store(&fsHostSource,mask);atomic_store(&fsPadSource,0);
    *buttons=mask;return true;
}
static unsigned fsContext(void *actor,void **character,FSVec3 *position,
                          FSVec3 *forward,FSVec3 *velocity,bool *air,bool *surf) {
    atomic_store(&fsAction,0);atomic_store(&fsLegacyFlag,UINT_MAX);
    atomic_store(&fsSupportState,UINT_MAX);
    if(!fsMapped((uintptr_t)actor,0x2200,VM_PROT_READ)||fsPtr(actor,0)!=fsBase+FS_PLAYER_VTABLE)
        return FS_WRONG_ACTOR;
    *position=(FSVec3){fsFloat(actor,0x1770),fsFloat(actor,0x1774),fsFloat(actor,0x1778)};
    float magnitude=fsFloat(actor,0x209c);
    atomic_store(&fsStickMagnitude,magnitude);
    if((fsU32(actor,0xc40)&0xe000u) || (fsU32(actor,0xc4c)&0x100u)
       || (fsU32(actor,0xce0)&0x80u) || fsFloat(actor,0x1d74)>0.000001f)
        return FS_COMBAT_BUSY;
    if(!fsLocomotion(actor,air,surf))return FS_NO_WALK_STATE;
    void *instance=(void *)fsPtr(actor,0x578);
    if(!fsMapped((uintptr_t)instance,0x88,VM_PROT_READ))return FS_NO_CHARACTER;
    *character=fsGetCharacter(actor);
    if(!fsMapped((uintptr_t)*character,0x2a8,VM_PROT_READ|VM_PROT_WRITE))return FS_NO_CHARACTER;
    uintptr_t body=fsPtr(*character,8),desired=fsPtr(*character,0x10);
    if(!fsMapped(body,0xc0,VM_PROT_READ) || !fsMapped(desired,0x70,VM_PROT_READ|VM_PROT_WRITE))
        return FS_NO_CHARACTER;
    uintptr_t backend=fsPtr((void *)body,0xb8);
    if(backend) {
        if(!fsMapped(backend,8,VM_PROT_READ))return FS_NO_CHARACTER;
        uintptr_t vt=fsPtr((void *)backend,0);
        if(!fsMapped(vt,0x60,VM_PROT_READ)
            || !fsMapped(fsPtr((void *)vt,0x58),4,VM_PROT_READ|VM_PROT_EXECUTE))return FS_NO_CHARACTER;
    } else if(!fsMapped(fsPtr((void *)body,0xa8),0x240,VM_PROT_READ))return FS_NO_CHARACTER;
    // v0.1 incorrectly treated character+0x40 -> +0x70 as "grounded".
    // Keep this value as diagnostics only; it never gates ground or air slides.
    uintptr_t legacy=fsPtr(*character,0x40),support=fsPtr(*character,0x20);
    if(fsMapped(legacy,0x71,VM_PROT_READ))atomic_store(&fsLegacyFlag,*((const uint8_t *)legacy+0x70));
    if(fsMapped(support,0x44,VM_PROT_READ))atomic_store(&fsSupportState,fsU32((void *)support,0x40));
    fsGetVelocity(*character,velocity);
    if(!fsChooseDirection(magnitude,fsU32(actor,0x1c74),forward))return FS_NO_DIRECTION;
    return FS_OK;
}
static bool fsShieldBodyValid(uintptr_t body) {
    // The verified native helper calls the backend setter on BOTH bodies.
    // Do not invoke it on a partial/inactive physics object.
    if(!fsMapped(body,0xc0,VM_PROT_READ))return false;
    uintptr_t backend=fsPtr((void *)body,0xb8);
    if(!fsMapped(backend,8,VM_PROT_READ))return false;
    uintptr_t vt=fsPtr((void *)backend,0);
    return fsMapped(vt,0x60,VM_PROT_READ)
        && fsMapped(fsPtr((void *)vt,0x48),4,VM_PROT_READ|VM_PROT_EXECUTE)
        && fsMapped(fsPtr((void *)vt,0x58),4,VM_PROT_READ|VM_PROT_EXECUTE);
}
static FSShield fsResolveShield(void *actor,void *character,bool surf) {
    FSShield shield={0};unsigned state=FS_SHIELD_NONE;
    uintptr_t action=atomic_load(&fsAction);
    // Standard SurfingOn uses gear+B8. WakeBoard uses gear+C0 and a different
    // helper type; never apply the standard shield API to a tow/sandseal helper.
    if(action!=FS_STANDARD_SURF_VTABLE && (!fsStandardSurfSession || surf))goto done;
    void *gear=fsGetGear(actor);
    state=FS_SHIELD_NO_GEAR;if(!fsMapped((uintptr_t)gear,0xc0,VM_PROT_READ))goto done;
    shield.helper=(void *)fsPtr(gear,0xb8);
    state=FS_SHIELD_NO_HELPER;if(!fsMapped((uintptr_t)shield.helper,0x78,VM_PROT_READ))goto done;
    state=FS_SHIELD_DETACHED;if(!(fsU32(shield.helper,0x74)&1u))goto done;
    state=FS_SHIELD_WRONG_CHARACTER;if(fsPtr(shield.helper,0x28)!=(uintptr_t)character)goto done;
    shield.body[0]=(void *)fsPtr(shield.helper,8);
    shield.body[1]=(void *)fsPtr(shield.helper,0x10);
    state=FS_SHIELD_BAD_BODY;
    for(unsigned i=0;i<2;i++)
        if(!fsShieldBodyValid((uintptr_t)shield.body[i])
            || shield.body[i]==(void *)fsPtr(character,8))goto done;
    state=FS_SHIELD_BAD_VELOCITY;
    for(unsigned i=0;i<2;i++) {
        fsGetBodyVelocity(shield.body[i],&shield.velocity[i]);
        if(!fsFiniteVec(shield.velocity[i]))goto done;
    }
    state=FS_SHIELD_READY;shield.ready=true;
done:
    atomic_store(&fsShieldState,state);return shield;
}
static void fsRecord(FSResult result,uint64_t buttons,FSVec3 position) {
    if(!result.event)return;
    unsigned n=atomic_fetch_add_explicit(&fsEventCount,1,memory_order_relaxed);
    if(n>=FS_EVENT_CAPACITY)return;
    FSEvent *e=&fsEvents[n];
    atomic_store(&e->event,result.event);atomic_store(&e->reason,result.reason);
    atomic_store(&e->at,fsNow());atomic_store(&e->buttons,buttons);
    atomic_store(&e->action,atomic_load(&fsAction));
    atomic_store(&e->shieldState,atomic_load(&fsShieldState));
    atomic_store(&e->stickMagnitude,atomic_load(&fsStickMagnitude));
    atomic_store(&e->duration,atomic_load(&fsDuration));
    for(unsigned i=0;i<3;i++)atomic_store(&e->direction[i],atomic_load(&fsDirection[i]));
    float p[3]={position.x,position.y,position.z};
    float v[3]={result.velocity.x,result.velocity.y,result.velocity.z};
    for(unsigned i=0;i<3;i++){atomic_store(&e->pos[i],p[i]);atomic_store(&e->velocity[i],v[i]);}
    atomic_store(&e->speed,result.speed);atomic_store(&e->travel,result.travel);
    atomic_store_explicit(&e->commit,n+1,memory_order_release);
}
__attribute__((noinline)) static void fsSampleInput(void) {
    uint64_t buttons=0;if(!fsPoll(&buttons))return;
    uint64_t previous=atomic_exchange(&fsSampledButtons,buttons);
    atomic_fetch_add(&fsInputSamples,1);atomic_store(&fsSampleTime,fsNow());
    if(buttons!=previous) {
        FSVec3 p={atomic_load(&fsPosition[0]),atomic_load(&fsPosition[1]),atomic_load(&fsPosition[2])};
        FSResult input={.event=4,.reason=atomic_load(&fsFrames)?atomic_load(&fsReason):FS_WRONG_ACTOR};
        fsRecord(input,buttons,p);
    }
}
static void fsApplyVelocity(void *character,const FSVec3 *request,const FSShield *shield,bool vertical) {
    if(shield->ready) {
        // Standard shield surfing uses the shield's own two rigid bodies as
        // its velocity source. A Link-only request can be overwritten by that
        // native synchronization. Use the same paired setter as the engine.
        // Horizontal dash preserves native Y sources. A centered-stick dash
        // explicitly requests vertical propulsion on both shield bodies/Link.
        FSVec3 shieldRequest={request->x,vertical?request->y:shield->velocity[0].y,request->z};
        fsSetShieldVelocity(shield->helper,&shieldRequest);
        atomic_fetch_add(&fsShieldWrites,1);
        for(unsigned i=0;i<2;i++) {
            FSVec3 v={0};fsGetBodyVelocity(shield->body[i],&v);
            atomic_store(&fsShieldVelocityAfter[i][0],v.x);
            atomic_store(&fsShieldVelocityAfter[i][1],v.y);
            atomic_store(&fsShieldVelocityAfter[i][2],v.z);
        }
    } else if(atomic_load(&fsShieldState)!=FS_SHIELD_NONE) {
        atomic_fetch_add(&fsShieldFallbacks,1);
    }
    FSVec3 after={0};fsSetVelocity(character,request);fsGetVelocity(character,&after);
    atomic_fetch_add(&fsWrites,1);
    atomic_store(&fsVelocityAfter[0],after.x);atomic_store(&fsVelocityAfter[1],after.y);
    atomic_store(&fsVelocityAfter[2],after.z);
}
static void fsTick(void *actor) {
    (void)atomic_load_explicit(&fsPhase,memory_order_acquire);
    fsOriginalTick(actor); // Native post once; CombatRush owns the surrounding call.
    atomic_fetch_add_explicit(&fsFrames,1,memory_order_relaxed);
    uint64_t buttons=0;bool available=fsPoll(&buttons),air=false,surf=false;
    FSVec3 position={0},forward={0},velocity={0};void *character=NULL;
    unsigned context=fsContext(actor,&character,&position,&forward,&velocity,&air,&surf),reason=context;
    if(!available)reason=FS_NO_INPUT;
    if(!atomic_load_explicit(&fsForeground,memory_order_relaxed))reason=FS_NOT_FOREGROUND;
    if(!fsCore.active || fsCore.actor!=(uintptr_t)actor) {
        fsSurfSession=false;fsStandardSurfSession=false;
    }
    FSShield shield={0};atomic_store(&fsShieldState,FS_SHIELD_NONE);
    if(context==FS_OK)shield=fsResolveShield(actor,character,surf);
    FSVec3 travelVelocity=shield.ready?shield.velocity[0]:velocity;
    float horizontal=fsFiniteVec(travelVelocity)?sqrtf(travelVelocity.x*travelVelocity.x+travelVelocity.z*travelVelocity.z):0;
    uint64_t now=fsNow();uintptr_t action=atomic_load(&fsAction);
    bool jump=action==0x1cce9c8u || action==0x1cd1580u
        || action==0x1cc9b88u || action==0x1cd3c28u;
    bool groundOrigin=fsGroundOrigin(&fsLaunchContext,(uintptr_t)actor,buttons,
                                     reason==FS_OK,air,surf,jump,now);
    bool surfOrigin=surf || (reason==FS_OK && jump && fsLaunchContext.surfLaunch);
    FSResult result=fsStep(&fsCore,(uintptr_t)actor,buttons,reason,position,forward,velocity,now,groundOrigin,surfOrigin);
    bool vertical=fsCore.direction.y>0.5f;
    if((fsCore.active || result.event==2) && (surf || surfOrigin))fsSurfSession=true;
    if((fsCore.active || result.event==2) && atomic_load(&fsAction)==FS_STANDARD_SURF_VTABLE)
        fsStandardSurfSession=true;
    if(result.apply && fsSurfSession && !vertical && horizontal>result.speed) {
        // Retain a faster shield's speed while honoring the newly selected,
        // fixed direction. Skipping the write would keep its OLD direction.
        result.speed=horizontal;result.velocity.x=fsCore.direction.x*horizontal;
        result.velocity.z=fsCore.direction.z*horizontal;
        atomic_fetch_add(&fsFasterNativeFrames,1);
    }
    if(result.apply) {
        // Writes both Havok body's velocity AND the controller's desired velocity.
        // Horizontal mode preserves native Y; vertical mode owns Y only during
        // the bounded boost window, then hands movement/gravity back to native.
        fsApplyVelocity(character,&result.velocity,&shield,vertical);
    } else if(result.event==2 && context==FS_OK && !air && !fsSurfSession && !vertical
              && result.reason!=FS_ACTOR_CHANGED && result.reason!=FS_COMBAT_BUSY) {
        // A final native request clears our remaining horizontal impulse. Do not
        // assume that an idle AI immediately resets a controller's desired speed.
        // Never zero a fall, damage/attack animation, or another actor's velocity.
        result.velocity=(FSVec3){0,velocity.y,0};result.speed=0;
        fsApplyVelocity(character,&result.velocity,&shield,false);
    }
    atomic_store(&fsButtons,buttons);atomic_store(&fsActor,(uintptr_t)actor);
    atomic_store(&fsLastCallback,fsNow());atomic_store(&fsAir,air);
    atomic_store(&fsSurf,surf);atomic_store(&fsSurfSessionSnapshot,fsSurfSession);
    atomic_store(&fsVertical,vertical);
    atomic_store(&fsDuration,fsCore.duration);
    float d[3]={fsCore.direction.x,fsCore.direction.y,fsCore.direction.z};
    for(unsigned i=0;i<3;i++)atomic_store(&fsDirection[i],d[i]);
    atomic_store(&fsReason,reason);atomic_store(&fsSpeed,result.speed);
    if(result.apply || result.event==2)atomic_store(&fsTravel,result.travel);
    float p[3]={position.x,position.y,position.z},v[3]={velocity.x,velocity.y,velocity.z};
    for(unsigned i=0;i<3;i++){atomic_store(&fsPosition[i],p[i]);atomic_store(&fsVelocity[i],v[i]);}
    fsRecord(result,buttons,position);
    if(result.event==2){fsSurfSession=false;fsStandardSurfSession=false;}
}
static bool fsFingerprint(uintptr_t base,unsigned off,const unsigned char *signature,size_t length) {
    atomic_store(&fsFailedRVA,off);
    if(!fsMapped(base+off,length,VM_PROT_READ|VM_PROT_EXECUTE)) {
        atomic_store(&fsInstallReason,10);return false;
    }
    if(memcmp((void *)(base+off),signature,length)) {
        atomic_store(&fsInstallReason,11);return false;
    }
    return true;
}
static unsigned fsDiscoverCompanion(uintptr_t *post,uintptr_t *originalCell) {
    // All launch dependencies are visible before their constructors execute.
    // A named incompatible/duplicate combat image is explicitly refused.
    bool found=false;*post=0;*originalCell=0;
    for(uint32_t i=1;i<_dyld_image_count();i++) {
        const char *name=_dyld_get_image_name(i);
        if(!name || (!strstr(name,".app/") && !strstr(name,"BotWCombatRush")))continue;
        bool named=strstr(name,"BotWCombatRush")!=NULL;
        const FSCompanionProfile *profile=NULL;
        const struct mach_header_64 *h=(const void *)_dyld_get_image_header(i);
        if(!h || h->magic!=MH_MAGIC_64 || h->ncmds>4096 || h->sizeofcmds>1024*1024) {
            if(named)return 2;continue;
        }
        const uint8_t *p=(const void *)(h+1),*end=p+h->sizeofcmds;
        for(uint32_t j=0;j<h->ncmds;j++) {
            if((size_t)(end-p)<8)return 2;
            const struct load_command *c=(const void *)p;
            if(c->cmdsize<8 || c->cmdsize>(size_t)(end-p))return 2;
            if(c->cmd==LC_UUID && c->cmdsize==sizeof(struct uuid_command))
                for(unsigned k=0;k<sizeof FS_COMPANIONS/sizeof FS_COMPANIONS[0];k++)
                    if(!memcmp(((const struct uuid_command *)p)->uuid,FS_COMPANIONS[k].uuid,16))
                        profile=&FS_COMPANIONS[k];
            p+=c->cmdsize;
        }
        if(!profile){if(named)return 2;continue;}
        uintptr_t slide=(uintptr_t)_dyld_get_image_vmaddr_slide(i);
        uintptr_t callback=slide+profile->postOffset;
        if(found || !fsMapped(callback,64,VM_PROT_READ|VM_PROT_EXECUTE)
            || memcmp((void *)callback,profile->signature,64))return 2;
        *post=callback;*originalCell=slide+profile->originalCellOffset;found=true;
    }
    return found?1u:0u;
}
__attribute__((noinline)) static void fsTryInstall(void) {
    unsigned expected=0;
    if(!atomic_compare_exchange_strong(&fsPhase,&expected,1))return;
    void *arr=fsModuleArray?*(void *const *)fsModuleArray:NULL;
    int n=fsModuleCount?*fsModuleCount:0;
    if(!arr || !fsModuleCount || n<1){atomic_store(&fsInstallReason,1);goto retry;}
    if(n>(int)FS_MODULE_CAPACITY){atomic_store(&fsInstallReason,2);goto reject;}
    if(!fsMapped((uintptr_t)arr,(size_t)n*FS_MODULE_STRIDE,VM_PROT_READ)) {
        atomic_store(&fsInstallReason,3);goto reject;
    }
    void *module=NULL;
    for(int i=0;i<n;i++) {
        void *entry=(uint8_t *)arr+(size_t)i*FS_MODULE_STRIDE;
        if(!strncmp(entry,"main",16)) {
            if(module){atomic_store(&fsInstallReason,4);goto reject;}module=entry;
        }
    }
    if(!module){atomic_store(&fsInstallReason,5);goto retry;}
    uintptr_t base=fsPtr(module,FS_MODULE_BASE_OFF),size=fsPtr(module,FS_MODULE_SIZE_OFF);
    if(!base || !size){atomic_store(&fsInstallReason,6);goto retry;}
    if(size<FS_MIN_MODULE_SIZE || size>0x40000000u || base>UINTPTR_MAX-size) {
        atomic_store(&fsInstallReason,7);goto reject;
    }
#define FS_CHECK(NAME) if(!fsFingerprint(base,FS_##NAME##_RVA,FS_SIG_##NAME,sizeof FS_SIG_##NAME))goto reject
    FS_CHECK(PLAYER_TICK);FS_CHECK(GET_CHARACTER);FS_CHECK(GET_VELOCITY);
    FS_CHECK(BODY_GET_VELOCITY);FS_CHECK(SET_VELOCITY);FS_CHECK(SET_VELOCITY_IMPL);
    FS_CHECK(BODY_SET_VELOCITY);
    FS_CHECK(GET_GEAR);FS_CHECK(SET_SHIELD_VELOCITY);
    FS_CHECK(INPUT_DIRECTION_BUILD);
    FS_CHECK(JUMP_ENTER);FS_CHECK(JUMP_CALC);
#undef FS_CHECK
    for(unsigned i=0;i<sizeof FS_LOCOMOTION/sizeof FS_LOCOMOTION[0];i++) {
        const FSLocomotionProfile *p=&FS_LOCOMOTION[i];uintptr_t table=base+p->vtable;
        if(!fsMapped(table,33u*8u,VM_PROT_READ)) {
            atomic_store(&fsInstallReason,14);goto reject;
        }
        uintptr_t e=fsPtr((void *)table,12u*8u),c=fsPtr((void *)table,31u*8u);
        if(e<base || c<base){atomic_store(&fsInstallReason,14);goto retry;}
        if(e!=base+p->enter || c!=base+p->calc) {
            atomic_store(&fsInstallReason,14);goto reject;
        }
    }
    uintptr_t companion=0,companionOriginal=0;
    unsigned companionKind=fsDiscoverCompanion(&companion,&companionOriginal);
    atomic_store(&fsCompanionPost,companion);atomic_store(&fsCompanionKind,companionKind);
    if(companionKind==2){atomic_store(&fsInstallReason,16);goto reject;}
    uintptr_t slot=base+FS_PLAYER_VTABLE+FS_PLAYER_SLOT*8;
    if(!fsMapped(slot,8,VM_PROT_READ|VM_PROT_WRITE)) {
        atomic_store(&fsInstallReason,12);goto reject;
    }
    uintptr_t current=fsPtr((void *)slot,0);
    if(fsPtr((void *)(base+FS_PLAYER_VTABLE),70u*8u)!=base+FS_LEGACY_SLOT70_RVA) {
        atomic_store(&fsInstallReason,19);goto reject;
    }
    if(companionKind==1 && current==base+FS_PLAYER_TICK_RVA) {
        atomic_store(&fsInstallReason,15);goto retry;
    }
    if(current!=(companionKind==1?companion:base+FS_PLAYER_TICK_RVA)) {
        atomic_store(&fsInstallReason,13);goto reject;
    }
    uintptr_t hookCell=slot;
    if(companionKind==1) {
        hookCell=companionOriginal;
        if(!fsMapped(hookCell,8,VM_PROT_READ|VM_PROT_WRITE)
            || fsPtr((void *)hookCell,0)!=base+FS_PLAYER_TICK_RVA) {
            atomic_store(&fsInstallReason,13);goto reject;
        }
    }
    fsBase=base;fsHookCell=hookCell;fsOriginalTick=(void *)(base+FS_PLAYER_TICK_RVA);
    fsGetCharacter=(void *)(base+FS_GET_CHARACTER_RVA);
    fsGetVelocity=(void *)(base+FS_GET_VELOCITY_RVA);
    fsSetVelocity=(void *)(base+FS_SET_VELOCITY_RVA);
    fsGetGear=(void *)(base+FS_GET_GEAR_RVA);
    fsGetBodyVelocity=(void *)(base+FS_BODY_GET_VELOCITY_RVA);
    fsSetShieldVelocity=(void *)(base+FS_SET_SHIELD_VELOCITY_RVA);
    atomic_store_explicit(&fsPhase,2,memory_order_release);
    atomic_store_explicit((_Atomic(uintptr_t) *)hookCell,(uintptr_t)fsTick,memory_order_release);
    atomic_store(&fsFailedRVA,0);atomic_store(&fsInstallReason,100);return;
reject:
    atomic_store(&fsPhase,3);return;
retry:
    atomic_store(&fsPhase,0);
}

static NSString *fsBoot;
static void fsSetup(void) {
    (void)FS_SIG_HOST_MODULE_OF;(void)FS_SIG_HOST_FILL;
    (void)FS_COMPANION_UUID;(void)FS_SIG_COMPANION_POST;
    (void)FS_COMPANION_V08_UUID;(void)FS_SIG_COMPANION_V08_POST;
    const struct mach_header_64 *header=(const void *)_dyld_get_image_header(0);
    intptr_t slide=_dyld_get_image_vmaddr_slide(0);
    if (!header || header->magic!=MH_MAGIC_64 || header->cputype!=CPU_TYPE_ARM64
        || header->filetype!=MH_EXECUTE || header->ncmds>4096 || header->sizeofcmds>1024*1024) {
        fsBoot=@"REFUSED: unsupported executable";return;
    }
    uintptr_t cheatsKeys=0;
    FSRange code={0};uintptr_t linkedit=0;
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
                FSRange r={lo,lo+(uintptr_t)s[j].size};
                if(!strncmp(seg->segname,"__TEXT",16) && !strncmp(s[j].sectname,"__text",16))code=r;
            }
        }
        at+=lc->cmdsize;
    }
    if(!symbols || !linkedit || !code.lo) {
        fsBoot=@"REFUSED: native host layout mismatch";return;
    }
    if(symbols->nsyms>1000000 || symbols->strsize>128*1024*1024u)goto malformed;
    const struct nlist_64 *ns=(const void *)(linkedit+symbols->symoff);
    const char *st=(const void *)(linkedit+symbols->stroff);
    if(!fsMapped((uintptr_t)ns,(size_t)symbols->nsyms*sizeof *ns,VM_PROT_READ)
        || !fsMapped((uintptr_t)st,symbols->strsize,VM_PROT_READ))goto malformed;
    for(uint32_t i=0;i<symbols->nsyms;i++) {
        uint32_t strx=ns[i].n_un.n_strx;
        if(!strx || strx>=symbols->strsize || (ns[i].n_type&N_STAB) || (ns[i].n_type&N_TYPE)!=N_SECT)continue;
        const char *s=st+strx;size_t left=symbols->strsize-strx;
        if(left>=7 && !memcmp(s,"_g_mod",7))fsModuleArray=(void *)(uintptr_t)(ns[i].n_value+(uint64_t)slide);
        if(left>=8 && !memcmp(s,"_g_nmod",8))fsModuleCount=(int *)(uintptr_t)(ns[i].n_value+(uint64_t)slide);
        if(left>=16 && !memcmp(s,"_dm_cheats_keys",16))cheatsKeys=(uintptr_t)(ns[i].n_value+(uint64_t)slide);
    }
    if(!fsMapped((uintptr_t)fsModuleArray,sizeof(void *),VM_PROT_READ)
        || !fsMapped((uintptr_t)fsModuleCount,4,VM_PROT_READ)) {
        fsBoot=@"REFUSED: module registry symbols unavailable";return;
    }
    if(!fsInside(cheatsKeys,4,code) || !fsMapped(cheatsKeys,4,VM_PROT_READ|VM_PROT_EXECUTE)) {
        fsBoot=@"REFUSED: host dm_cheats_keys symbol unavailable";return;
    }
    fsCheatsKeys=(uint64_t (*)(void))cheatsKeys;
    fsBoot=@"Host held buttons bound via upstream dm_cheats_keys(). Passive reads; no extra Npad sampling or latch consumption. Awaiting continuous Player post slot 69; chain compatible CombatRush after its install.";
    return;
malformed:
    fsBoot=@"REFUSED: malformed or incompatible Mach-O metadata";
}

static const char *fsReasonName(unsigned reason) {
    switch(reason) {
        case FS_OK:return "ready";
        case FS_NO_INPUT:return "host held-input source unavailable";
        case FS_NOT_FOREGROUND:return "app inactive";
        case FS_WRONG_ACTOR:return "unexpected player object";
        case FS_NO_WALK_STATE:return "not an allowed active ground/air/shield-surf movement action";
        case FS_NO_CHARACTER:return "native character controller unavailable";
        case FS_AIRBORNE:return "reserved legacy reason (ground check disabled)";
        case FS_COMBAT_BUSY:return "native slow/rush readiness or queued warp is active";
        case FS_CONFLICTING_BUTTON:return "Y/L/R/ZR conflict; X+A is the chord and ZL is allowed";
        case FS_BAD_NUMBER:return "invalid position, direction, or velocity";
        case FS_FINISHED:return "duration complete; native movement resumed";
        case FS_BLOCKED:return "actual forward motion blocked";
        case FS_TIMING_GAP:return "frame gap or pause";
        case FS_COOLDOWN:return "cooldown; break X+A then press the missing key again";
        case FS_ACTOR_CHANGED:return "player changed or reloaded";
        case FS_NO_DIRECTION:return "native left-stick direction fields invalid";
        default:return "unknown";
    }
}
static void fsLog(NSString *format,...) NS_FORMAT_FUNCTION(1,2);
static void fsLog(NSString *format,...) {
    va_list args;va_start(args,format);
    NSString *s=[[NSString alloc] initWithFormat:format arguments:args];va_end(args);
    NSLog(@"[BotWForwardSlide] %@",s);
    if(fsFile){fprintf(fsFile,"%s\n",s.UTF8String?:"?");fflush(fsFile);}
}
static void fsReport(void) {
    static unsigned lastPhase=UINT_MAX,lastReason=UINT_MAX,read=0,ticks=0;
    fsTryInstall();
    unsigned phase=atomic_load(&fsPhase),reason=atomic_load(&fsInstallReason);
    if(phase!=lastPhase || reason!=lastReason) {
        fsLog(@"install: phase=%u reason=%u failed_rva=0x%x; phase 2=installed; phase 3=refused",
              phase,reason,atomic_load(&fsFailedRVA));lastPhase=phase;lastReason=reason;
    }
    unsigned total=atomic_load_explicit(&fsEventCount,memory_order_acquire);
    while(read<total && read<FS_EVENT_CAPACITY) {
        FSEvent *e=&fsEvents[read];
        if(atomic_load_explicit(&e->commit,memory_order_acquire)!=read+1)break;
        unsigned kind=atomic_load(&e->event),why=atomic_load(&e->reason);
        fsLog(@"event=%s reason=%s buttons=0x%llx position=(%.3f,%.3f,%.3f) requested_velocity=(%.3f,%.3f,%.3f) speed=%.2f actual_travel=%.3f action_vtable_rva=0x%llx t_ms=%.3f shield_state=%u stick_magnitude=%.3f fixed_direction=(%.3f,%.3f,%.3f) duration_s=%.2f",
              kind==1?"SLIDE_START":kind==2?"SLIDE_END":kind==4?"RAW_INPUT_CHANGE":"CHORD_REFUSED",fsReasonName(why),
              (unsigned long long)atomic_load(&e->buttons),
              (double)atomic_load(&e->pos[0]),(double)atomic_load(&e->pos[1]),(double)atomic_load(&e->pos[2]),
              (double)atomic_load(&e->velocity[0]),(double)atomic_load(&e->velocity[1]),(double)atomic_load(&e->velocity[2]),
              (double)atomic_load(&e->speed),(double)atomic_load(&e->travel),
              (unsigned long long)atomic_load(&e->action),(double)atomic_load(&e->at)/1e6,
              atomic_load(&e->shieldState),(double)atomic_load(&e->stickMagnitude),
              (double)atomic_load(&e->direction[0]),(double)atomic_load(&e->direction[1]),(double)atomic_load(&e->direction[2]),
              (double)atomic_load(&e->duration)/1e9);read++;
    }
    if(ticks++%10==0) {
        fsLog(@"status: physical_callbacks=%llu velocity_requests=%llu actor=%p buttons=0x%llx context=%s foreground=%u native_velocity=(%.3f,%.3f,%.3f) actual_position=(%.3f,%.3f,%.3f) requested_speed=%.2f actual_travel=%.3f",
              (unsigned long long)atomic_load(&fsFrames),(unsigned long long)atomic_load(&fsWrites),
              (void *)atomic_load(&fsActor),(unsigned long long)atomic_load(&fsButtons),
              atomic_load(&fsFrames)?fsReasonName(atomic_load(&fsReason)):"awaiting player callbacks",(unsigned)atomic_load(&fsForeground),
              (double)atomic_load(&fsVelocity[0]),(double)atomic_load(&fsVelocity[1]),(double)atomic_load(&fsVelocity[2]),
              (double)atomic_load(&fsPosition[0]),(double)atomic_load(&fsPosition[1]),(double)atomic_load(&fsPosition[2]),
              (double)atomic_load(&fsSpeed),(double)atomic_load(&fsTravel));
        uint64_t last=atomic_load(&fsLastCallback),now=fsNow();
        fsLog(@"input/state: host_held=0x%llx pad_held=0x%llx action_vtable_rva=0x%llx air_action=%u legacy_flag70=%u support_state=%u callback_age_ms=%.1f; legacy_flag70 never gates activation",
              (unsigned long long)atomic_load(&fsHostSource),(unsigned long long)atomic_load(&fsPadSource),
              (unsigned long long)atomic_load(&fsAction),(unsigned)atomic_load(&fsAir),
              atomic_load(&fsLegacyFlag),atomic_load(&fsSupportState),
              last && now>=last?(double)(now-last)/1e6:-1.0);
        uintptr_t observed=0,engine=0,slot=fsBase?fsBase+FS_PLAYER_VTABLE+FS_PLAYER_SLOT*8:0;
        if(fsMapped(fsHookCell,8,VM_PROT_READ))observed=fsPtr((void *)fsHookCell,0);
        if(fsMapped(slot,8,VM_PROT_READ))engine=fsPtr((void *)slot,0);
        fsLog(@"update/input: engine_slot69=%p hook_cell=%p observed=%p hook_intact=%u chained_original=%p companion_kind=%u companion_post=%p independent_input_samples=%llu sampled_buttons=0x%llx sample_age_ms=%.1f; reason 15=waiting for CombatRush install, 16=incompatible companion, 19=old slide hook still installed",
              (void *)engine,(void *)fsHookCell,(void *)observed,(unsigned)(observed==(uintptr_t)fsTick),(void *)fsOriginalTick,
              atomic_load(&fsCompanionKind),(void *)atomic_load(&fsCompanionPost),
              (unsigned long long)atomic_load(&fsInputSamples),(unsigned long long)atomic_load(&fsSampledButtons),
              atomic_load(&fsSampleTime)?(double)(now-atomic_load(&fsSampleTime))/1e6:-1.0);
        fsLog(@"velocity_readback_after_request=(%.3f,%.3f,%.3f); compare with actual_position/actual_travel to distinguish a velocity write from movement",
              (double)atomic_load(&fsVelocityAfter[0]),(double)atomic_load(&fsVelocityAfter[1]),
              (double)atomic_load(&fsVelocityAfter[2]));
        fsLog(@"shield: surf_action=%u surf_session=%u faster_native_frames=%llu; no end-of-burst horizontal braking for shield surfing, including its native jump/landing transitions",
              (unsigned)atomic_load(&fsSurf),(unsigned)atomic_load(&fsSurfSessionSnapshot),
              (unsigned long long)atomic_load(&fsFasterNativeFrames));
        fsLog(@"direction: native_left_stick_magnitude=%.3f deadzone=%.2f fixed_world_direction=(%.3f,%.3f,%.3f) vertical_mode=%u; snapshot at activation; world heading uses native camera-relative input yaw; vertical travel is height change",
              (double)atomic_load(&fsStickMagnitude),(double)FS_STICK_DEADZONE,
              (double)atomic_load(&fsDirection[0]),(double)atomic_load(&fsDirection[1]),(double)atomic_load(&fsDirection[2]),
              (unsigned)atomic_load(&fsVertical));
        fsLog(@"duration: selected=%.2fs ground=%.2fs up=%.2fs shield=%.2fs air=%.2fs; selected once at activation, retained across jump/landing",
              (double)atomic_load(&fsDuration)/1e9,(double)FS_GROUND_DURATION_NS/1e9,
              (double)FS_UP_DURATION_NS/1e9,(double)FS_SHIELD_DURATION_NS/1e9,(double)FS_DURATION_NS/1e9);
        fsLog(@"shield_physics: state=%u paired_velocity_requests=%llu fallback_link_only=%llu body0_after=(%.3f,%.3f,%.3f) body1_after=(%.3f,%.3f,%.3f); state 0=not standard active surf, 1=ready, 2=gear unavailable, 3=helper unavailable, 4=detached, 5=character mismatch, 6=body/backend unavailable, 7=invalid velocity; readback shows last paired request",
              atomic_load(&fsShieldState),(unsigned long long)atomic_load(&fsShieldWrites),
              (unsigned long long)atomic_load(&fsShieldFallbacks),
              (double)atomic_load(&fsShieldVelocityAfter[0][0]),(double)atomic_load(&fsShieldVelocityAfter[0][1]),(double)atomic_load(&fsShieldVelocityAfter[0][2]),
              (double)atomic_load(&fsShieldVelocityAfter[1][0]),(double)atomic_load(&fsShieldVelocityAfter[1][1]),(double)atomic_load(&fsShieldVelocityAfter[1][2]));
        unsigned events=atomic_load(&fsEventCount);
        fsLog(@"events: retained=%u omitted=%u capacity=%u; action/timestamp now included in every retained event",
              events<FS_EVENT_CAPACITY?events:FS_EVENT_CAPACITY,
              events>FS_EVENT_CAPACITY?events-FS_EVENT_CAPACITY:0u,FS_EVENT_CAPACITY);
    }
}
__attribute__((constructor)) static void fsLoad(void) {
    @autoreleasepool {
        if(![[NSBundle mainBundle].bundleIdentifier hasPrefix:@"org.nxnative.01007ef00011e000"])return;
        fsSetup();if([fsBoot hasPrefix:@"REFUSED:"])atomic_store(&fsPhase,3);
        fsQueue=dispatch_queue_create("org.botw.forwardslide.log",DISPATCH_QUEUE_SERIAL);
        fsActiveToken=[[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification *n){(void)n;atomic_store(&fsForeground,true);}];
        fsInactiveToken=[[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil usingBlock:^(NSNotification *n){(void)n;atomic_store(&fsForeground,false);}];
        dispatch_async(dispatch_get_main_queue(),^{
            atomic_store(&fsForeground,UIApplication.sharedApplication.applicationState==UIApplicationStateActive);
        });
        dispatch_async(fsQueue,^{@autoreleasepool {
            NSString *documents=NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,NSUserDomainMask,YES).firstObject;
            if(documents)fsFile=fopen([documents stringByAppendingPathComponent:@"BotWForwardSlide.log"].fileSystemRepresentation,"w");
            fsLog(@"loaded EXPERIMENTAL v0.8; combat v0.7/v0.8 compatibility; Nintendo X+A (0x5); direction fixed from native LEFT stick; centered stick=world-up; ground=0.30s up=0.40s shield=0.60s air=0.80s; duration fixed at activation; exact supplied DmIOS 1.9.0; changed durations device verification pending");
            fsLog(@"%@",fsBoot);
            fsLog(@"Update source is Player post slot 69. With CombatRush v0.7/v0.8, extend its writable original-callback cell, retaining its existing vtable hook and cached callbacks; otherwise hook native slot 69. Slot 70 is untouched. Start=%.1f end=%.1f ground=%.2fs up=%.2fs shield=%.2fs air=%.2fs; LEFT-stick world heading or world-up selected once; native vertical handoff retained.",
                  (double)FS_START_SPEED,(double)FS_END_SPEED,(double)FS_GROUND_DURATION_NS/1e9,
                  (double)FS_UP_DURATION_NS/1e9,(double)FS_SHIELD_DURATION_NS/1e9,(double)FS_DURATION_NS/1e9);
            fsLog(@"Native B input remains untouched, but is not part of the new trigger. Shield-surf states are recognized, native faster speed is retained and the skill never requests SurfingOff or unequip.");
            fsLog(@"Standard active shield surf synchronizes both shield rigid bodies through native 0x11eb7cc, alongside the CharacterController request. Horizontal dash preserves native vertical sources; up-dash synchronizes its upward request. No detach/reattach or transition API is invoked. Faster native horizontal shield speed is retained along the selected direction.");
            fsLog(@"Ground input: X can enter the verified Jump action before A arrives; that action is now allowed. Jump/step/landing transitions do not terminate an otherwise allowed burst. Holding X+A never repeats automatically; after the window/cooldown, release either key then press it again.");
            fsInputTimer=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,fsQueue);
            dispatch_source_set_timer(fsInputTimer,dispatch_time(DISPATCH_TIME_NOW,0),NSEC_PER_SEC/120,NSEC_PER_MSEC);
            dispatch_source_set_event_handler(fsInputTimer,^{fsSampleInput();});dispatch_resume(fsInputTimer);
            fsTimer=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,fsQueue);
            dispatch_source_set_timer(fsTimer,dispatch_time(DISPATCH_TIME_NOW,0),NSEC_PER_MSEC*500,NSEC_PER_MSEC*50);
            dispatch_source_set_event_handler(fsTimer,^{@autoreleasepool{fsReport();}});dispatch_resume(fsTimer);
        }});
    }
}

