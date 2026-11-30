#ifndef FR_BLUE_FLAME_H
#define FR_BLUE_FLAME_H
#include "BlueFlameProfile.h"

#define FR_BLUE_SCALE 0.40f
#define FR_BLUE_LIFT 0.75f
#define FR_BLUE_RETRY_NS UINT64_C(500000000)
typedef struct {uintptr_t object;uint32_t generation,padding;} FRBlueHandle;
typedef struct {
    FRBlueHandle handle;
    bool bound;
    uint64_t session,created,nextTry;
    FRVec3 anchor;
} FRBlueState;
static FRBlueState frBlue;
static _Atomic(bool) frBlueReady,frBlueLive;
static _Atomic(unsigned) frBlueStatus,frBlueBadRVA,frBlueAttempts,frBlueEmits;
static _Atomic(unsigned) frBlueStarts,frBlueStops,frBlueStale,frBlueKey;
static void (*frBlueEmit)(void *,const char *,FRBlueHandle *);
static void (*frBlueEnd)(FRBlueHandle *);
static void *(*frBlueResource)(void *);

/* Called by installation before the Player callback becomes active. Never
 * changes the main install decision or its primary ABI failure field. */
static void frBindBlueFlame(uintptr_t base) {
    atomic_store(&frBlueReady,false);
    for(unsigned i=0;i<sizeof FR_BLUE_SIGNATURES/sizeof FR_BLUE_SIGNATURES[0];i++) {
        const FRBlueSignature *s=FR_BLUE_SIGNATURES+i;
        if(!frMapped(base+s->rva,s->length,VM_PROT_READ|VM_PROT_EXECUTE) ||
           memcmp((void *)(base+s->rva),s->bytes,s->length)) {
            atomic_store(&frBlueBadRVA,s->rva);atomic_store(&frBlueStatus,10);return;
        }
    }
    frBlueEmit=(void *)(base+0xf50e80);frBlueEnd=(void *)(base+0x56d010);
    frBlueResource=(void *)(base+0xf4ff34);
    atomic_store(&frBlueBadRVA,0);atomic_store(&frBlueStatus,0);
    atomic_store_explicit(&frBlueReady,true,memory_order_release);
}
static bool frBlueHandleLive(void) {
    uintptr_t p=frBlue.handle.object;
    return p && frMapped(p,0x184,VM_PROT_READ|VM_PROT_WRITE) &&
        frU32((void *)p,0x20)==frBlue.handle.generation;
}
static void frBlueStop(void) {
    if(frBlueHandleLive()) {
        uintptr_t p=frBlue.handle.object;
        // These are the two pointers dereferenced by the original stop path.
        if(frMapped(frPtr((void *)p,0x28),0x38,VM_PROT_READ) &&
           frMapped(frPtr((void *)p,0x30),8,VM_PROT_READ)) {
            frBlueEnd(&frBlue.handle);atomic_fetch_add(&frBlueStops,1);
        } else atomic_fetch_add(&frBlueStale,1);
    } else if(frBlue.handle.object)atomic_fetch_add(&frBlueStale,1);
    memset(&frBlue.handle,0,sizeof frBlue.handle);
    atomic_store(&frBlueLive,false);atomic_store(&frBlueKey,0);
}
static void frBluePin(FRVec3 anchor) {
    if(!frBlueHandleLive())return;
    unsigned char *p=(void *)frBlue.handle.object;
    FRVec3 position=anchor;position.y+=FR_BLUE_LIFT;
    const FRVec3 scale={FR_BLUE_SCALE,FR_BLUE_SCALE,FR_BLUE_SCALE};
    memcpy(p+0xa8,&position,sizeof position);
    memcpy(p+0xb4,&scale,sizeof scale);memcpy(p+0x10c,&scale,sizeof scale);
    uint32_t flags=frU32(p,0x180)|4u|0x800u;memcpy(p+0x180,&flags,4);
}
static void *frBlueFindUser(void *actor) {
    if(!frMapped((uintptr_t)actor,0x570,VM_PROT_READ) ||
       frPtr(actor,0)!=frBase+FR_PLAYER_VTABLE){atomic_store(&frBlueStatus,1);return NULL;}
    uintptr_t link=frPtr(actor,0x568);
    if(!frMapped(link,0x50,VM_PROT_READ)){atomic_store(&frBlueStatus,1);return NULL;}
    uintptr_t user=frPtr((void *)link,0x48);
    if(!frMapped(user,0xd8,VM_PROT_READ|VM_PROT_WRITE)){atomic_store(&frBlueStatus,1);return NULL;}
    uintptr_t internal=frPtr((void *)user,0x30);
    if(!frMapped(internal,0x20,VM_PROT_READ)){atomic_store(&frBlueStatus,2);return NULL;}
    uintptr_t iface=frPtr((void *)internal,0x18);
    if(!frMapped(iface,8,VM_PROT_READ)){atomic_store(&frBlueStatus,2);return NULL;}
    uintptr_t vt=frPtr((void *)iface,0);
    if(!frMapped(vt+0x20,8,VM_PROT_READ) ||
       !frMapped(frPtr((void *)vt,0x20),4,VM_PROT_READ|VM_PROT_EXECUTE)) {
        atomic_store(&frBlueStatus,2);return NULL;
    }
    void *resource=frBlueResource((void *)internal);
    if(!frMapped((uintptr_t)resource,0x78,VM_PROT_READ) ||
       !*((const uint8_t *)resource+0x74)){atomic_store(&frBlueStatus,3);return NULL;}
    return (void *)user;
}

/* Observe the already committed logical anchor. This API accepts a CONST
 * core and never accepts/cancels a teleport, edits a button or clears a mark.
 * All native effect operations run only from the existing Player post. */
static void frSyncBlueFlame(const FRCore *core,void *actor,uint64_t now,bool mayEmit) {
    if(!atomic_load_explicit(&frBlueReady,memory_order_acquire))return;
    if(!core->hasAnchor || !FRFinite(core->anchor)) {
        frBlueStop();frBlue.bound=false;frBlue.nextTry=0;
        atomic_store(&frBlueStatus,0);return;
    }
    bool changed=!frBlue.bound || frBlue.session!=core->session ||
        frBlue.created!=core->created || FRDistance2(frBlue.anchor,core->anchor)>0.000001;
    if(changed) {
        frBlueStop();frBlue.bound=true;frBlue.session=core->session;
        frBlue.created=core->created;frBlue.anchor=core->anchor;frBlue.nextTry=0;
    }
    if(frBlueHandleLive()) {
        frBluePin(core->anchor);atomic_store(&frBlueLive,true);atomic_store(&frBlueStatus,5);return;
    }
    if(frBlue.handle.object) {
        atomic_fetch_add(&frBlueStale,1);memset(&frBlue.handle,0,sizeof frBlue.handle);
        atomic_store(&frBlueLive,false);atomic_store(&frBlueKey,0);
    }
    if(!mayEmit){atomic_store(&frBlueStatus,7);return;}
    if(now<frBlue.nextTry)return;
    frBlue.nextTry=now+FR_BLUE_RETRY_NS;atomic_fetch_add(&frBlueAttempts,1);
    void *user=frBlueFindUser(actor);if(!user)return;
    // Native parent event is in Player_GameRom. The child is a fallback if
    // that resource version only allows direct particle-key emission.
    static const char *const keys[]={"Chemical_BlueFire","Chemical_BlueFire_00"};
    for(unsigned i=0;i<2;i++) {
        memset(&frBlue.handle,0,sizeof frBlue.handle);atomic_fetch_add(&frBlueEmits,1);
        frBlueEmit(user,keys[i],&frBlue.handle);
        if(frBlueHandleLive()) {
            atomic_fetch_add(&frBlueStarts,1);atomic_store(&frBlueKey,i+1);
            frBluePin(core->anchor);atomic_store(&frBlueLive,true);atomic_store(&frBlueStatus,5);return;
        }
    }
    memset(&frBlue.handle,0,sizeof frBlue.handle);atomic_store(&frBlueStatus,4);
}
#endif
