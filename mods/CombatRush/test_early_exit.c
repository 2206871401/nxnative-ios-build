#include "EarlyExit.h"
#include <assert.h>
#include <stdio.h>
int main(void) {
    BREarlyExit s;
    brExitReset(&s,0x10a);assert(!brExitPoll(&s,0x10a,true));
    assert(!brExitPoll(&s,0x102,true));assert(!brExitPoll(&s,0x100,true));
    assert(brExitPoll(&s,0x102,true));assert(s.requested);
    assert(!brExitPoll(&s,0x102,true));assert(!brExitPoll(&s,0x100,true));
    assert(!brExitPoll(&s,0x102,true));
    puts("PASS: held activation B never exits; new B edge exits once, with ZL allowed");
    brExitReset(&s,0x108);assert(brExitPoll(&s,0x10a,true));
    puts("PASS: a fresh B during an existing rush works even while ZL and attack Y remain held");
    brExitReset(&s,0x100);assert(!brExitPoll(&s,0x102,false));
    assert(!brExitPoll(&s,0x102,true));assert(!s.requested);
    assert(!brExitPoll(&s,0x100,true));assert(brExitPoll(&s,2,true));
    puts("PASS: stale/inactive B input is consumed, never deferred into a later automatic exit");
    brExitReset(&s,0x108);assert(!s.requested && !s.applied);
    assert(!brExitPoll(&s,0x108,true));assert(!brExitPoll(&s,0x100,true));
    assert(brExitPoll(&s,2,true));
    puts("PASS: a new rush resets exit ownership; Y alone is unaffected; B also works without ZL");
}
