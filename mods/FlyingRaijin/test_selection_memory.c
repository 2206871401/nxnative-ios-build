#include "SelectionMemory.h"
#include <assert.h>
#include <stdio.h>
int main(void) {
    uint64_t s=0;
    assert(!FRSelectionCanRestore(s));
    s=FRSelectionChoice(s,8);
    assert(s&FR_SEL_WANT);
    s=FRSelectionTransition(s);
    assert(FRSelectionCanRestore(s));
    assert(FRSelectionObserve(s,6)==s);
    s=FRSelectionBeginReload(s);
    assert(!FRSelectionCanRestore(s));
    assert(FRSelectionObserve(s,6)==s);
    s=FRSelectionEndReload(s);
    assert(FRSelectionCanRestore(s));
    s=FRSelectionClaim(s);
    assert(!FRSelectionCanRestore(s));
    s=FRSelectionFinish(s,false);
    assert(FRSelectionCanRestore(s));
    s=FRSelectionFinish(FRSelectionClaim(s),true);
    assert((s&FR_SEL_FLAGS)==(FR_SEL_WANT|FR_SEL_KNOWN));
    s=FRSelectionTransition(s);
    uint64_t stale=s;
    s=FRSelectionChoice(s,6);
    assert(s!=stale && !(s&FR_SEL_WANT) && !(s&FR_SEL_PENDING));
    s=FRSelectionEndReload(FRSelectionBeginReload(s));
    assert(!FRSelectionCanRestore(s));
    s=FRSelectionChoice(s,-1);
    assert(!(s&FR_SEL_WANT));
    assert(FRSelectionObserve(s,99)==s);
    puts("PASS selection state: reload/retry, manual choice wins, stale revisions, no forced startup selection");
}
