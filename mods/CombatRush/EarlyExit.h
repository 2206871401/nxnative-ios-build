// Per-plugin-rush B edge. All access belongs to the native game thread.
#ifndef BOTW_RUSH_EARLY_EXIT_H
#define BOTW_RUSH_EARLY_EXIT_H
#include <stdbool.h>
#include <stdint.h>
typedef struct { uint64_t previous; bool requested,applied; } BREarlyExit;
static void brExitReset(BREarlyExit *s,uint64_t buttons) {
    *s=(BREarlyExit){.previous=buttons};
}
static bool brExitPoll(BREarlyExit *s,uint64_t buttons,bool fresh) {
    bool edge=(buttons&UINT64_C(2)) && !(s->previous&UINT64_C(2));
    s->previous=buttons; // stale/held input must not turn into a later fresh edge
    if(!fresh || !edge || s->requested)return false;
    s->requested=true;return true;
}
#endif
