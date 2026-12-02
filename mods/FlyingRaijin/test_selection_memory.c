#include "SelectionMemory.h"
#include <assert.h>
#include <stdio.h>
int main(void) {
    uint64_t s=0;
    assert(!FRSelectionCanRestore(s));
    assert(!FRSelectionNeedsRestore(s,6));
    s=FRSelectionChoice(s,8);
    assert(s&FR_SEL_WANT);
    assert(!FRSelectionNeedsRestore(s,8));
    /* Unprompted fast-travel/shrine warp reset to amiibo (ID6) without unload/reload
     * must trigger restoration and NEVER clear FR_SEL_WANT. */
    assert(FRSelectionNeedsRestore(s,6));
    uint64_t obs=FRSelectionObserve(s,6);
    assert((obs&FR_SEL_WANT) && (obs&FR_SEL_PENDING));
    assert(FRSelectionCanRestore(obs));
    s=FRSelectionTransition(s);
    assert(FRSelectionCanRestore(s));
    assert(FRSelectionObserve(s,6)==s);
    s=FRSelectionBeginReload(s);
    assert(!FRSelectionCanRestore(s));
    assert(!FRSelectionNeedsRestore(s,6));
    assert(FRSelectionObserve(s,6)==s);
    s=FRSelectionEndReload(s);
    assert(FRSelectionCanRestore(s));
    assert(FRSelectionNeedsRestore(s,6));
    s=FRSelectionClaim(s);
    assert(!FRSelectionCanRestore(s));
    assert(!FRSelectionNeedsRestore(s,6));
    s=FRSelectionFinish(s,false);
    assert(FRSelectionCanRestore(s));
    s=FRSelectionFinish(FRSelectionClaim(s),true);
    assert((s&FR_SEL_FLAGS)==(FR_SEL_WANT|FR_SEL_KNOWN));
    assert(!FRSelectionNeedsRestore(s,8));
    /* A second late reset to amiibo AFTER a prior restore finished must still restore. */
    assert(FRSelectionNeedsRestore(s,6));
    s=FRSelectionTransition(s);
    uint64_t stale=s;
    s=FRSelectionChoice(s,6);
    assert(s!=stale && !(s&FR_SEL_WANT) && !(s&FR_SEL_PENDING));
    assert(!FRSelectionNeedsRestore(s,6));
    s=FRSelectionEndReload(FRSelectionBeginReload(s));
    assert(!FRSelectionCanRestore(s));
    assert(!FRSelectionNeedsRestore(s,6));
    s=FRSelectionChoice(s,-1);
    assert(!(s&FR_SEL_WANT));
    assert(FRSelectionObserve(s,99)==s);
    puts("PASS selection state: reload/retry, unprompted fast-travel amiibo reset, manual choice wins, stale revisions, no forced startup selection");
}
