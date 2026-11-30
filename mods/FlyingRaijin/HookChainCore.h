#ifndef FR_HOOK_CHAIN_CORE_H
#define FR_HOOK_CHAIN_CORE_H
#include <stdint.h>
#include <stdbool.h>

/* This planner does not dereference addresses. The installer must first verify
 * each image UUID, code prefix, mapping/protections and module fingerprint.
 * All loaded known companions must be present in this snapshot, including
 * those whose constructors have not installed their hooks yet.
 */
typedef enum { FR_CHAIN_WAIT, FR_CHAIN_READY, FR_CHAIN_REFUSE } FRChainState;
typedef struct {
    uintptr_t nativePost,slotAddress,slotValue;
    bool profilesVerified,slotWritable;
    bool combatLoaded,slideLoaded;
    uintptr_t combatPost,combatCell,combatOriginal;
    uintptr_t slidePost,slideCell,slideOriginal;
    bool combatCellWritable,slideCellWritable;
} FRChainView;
typedef struct {
    FRChainState state;
    uintptr_t cell,expected,original;
} FRChainPlan;

static inline FRChainPlan FRPlanHookChain(FRChainView v) {
    FRChainPlan p={.state=FR_CHAIN_REFUSE};
    if(!v.profilesVerified || !v.nativePost || !v.slotAddress || !v.slotValue)
        return p;
    if(v.combatLoaded && (!v.combatPost || !v.combatCell ||
       v.combatPost==v.nativePost || !v.combatCellWritable))return p;
    if(v.slideLoaded && (!v.slidePost || !v.slideCell ||
       v.slidePost==v.nativePost || !v.slideCellWritable))return p;
    if(v.combatLoaded && v.slideLoaded &&
       (v.combatPost==v.slidePost || v.combatCell==v.slideCell))return p;
    if(!v.combatLoaded && !v.slideLoaded) {
        if(v.slotValue!=v.nativePost || !v.slotWritable)return p;
        p=(FRChainPlan){FR_CHAIN_READY,v.slotAddress,v.nativePost,v.nativePost};
        return p;
    }
    /* The existing slide installer refuses an unexpected combat original.
     * Installing Raijin before the slide has chained in would prevent it from
     * ever installing. Wait for the complete existing chain, then append at
     * its verified tail; never change a companion's parent callback.
     */
    if(v.slotValue==v.nativePost) {
        p.state=FR_CHAIN_WAIT;return p;
    }
    if(v.combatLoaded) {
        if(v.slotValue!=v.combatPost)return p;
        if(v.slideLoaded) {
            if(v.combatOriginal==0 || v.combatOriginal==v.nativePost) {
                p.state=FR_CHAIN_WAIT;return p;
            }
            if(v.combatOriginal!=v.slidePost)return p;
        } else {
            if(v.combatOriginal==0){p.state=FR_CHAIN_WAIT;return p;}
            if(v.combatOriginal!=v.nativePost)return p;
            return (FRChainPlan){FR_CHAIN_READY,v.combatCell,v.nativePost,v.nativePost};
        }
    } else if(v.slotValue!=v.slidePost)return p;
    if(v.slideOriginal==0){p.state=FR_CHAIN_WAIT;return p;}
    if(v.slideOriginal!=v.nativePost)return p;
    return (FRChainPlan){FR_CHAIN_READY,v.slideCell,v.nativePost,v.nativePost};
}
#endif
