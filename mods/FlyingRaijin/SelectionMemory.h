#ifndef FR_SELECTION_MEMORY_H
#define FR_SELECTION_MEMORY_H
#include <stdint.h>
#include <stdbool.h>

/* Session-only preference. No save-data values are changed. Revision bits
 * let a delayed observation lose its CAS to an explicit UI choice/reload. */
#define FR_SEL_WANT UINT64_C(1)
#define FR_SEL_PENDING UINT64_C(2)
#define FR_SEL_BUSY UINT64_C(4)
#define FR_SEL_KNOWN UINT64_C(8)
#define FR_SEL_FLAGS UINT64_C(15)
static inline uint64_t FRSelectionRevision(uint64_t s) {
    return (s+UINT64_C(16))&~FR_SEL_FLAGS;
}
static inline uint64_t FRSelectionChoice(uint64_t s,int rune) {
    return FRSelectionRevision(s)|FR_SEL_KNOWN|(rune==8?FR_SEL_WANT:0);
}
static inline uint64_t FRSelectionObserve(uint64_t s,int rune) {
    if(s&(FR_SEL_BUSY|FR_SEL_PENDING) || rune< -1 || rune>8)return s;
    /* Outside the rune wheel, an unprompted drop from ID8 back to a vanilla
     * rune (e.g. map fast-travel / shrine warp / stage reset reloading saved
     * amiibo) must schedule restoration rather than erasing FR_SEL_WANT.
     * Only explicit rune-wheel selection (FRSelectionChoice) clears WANT. */
    if((s&FR_SEL_WANT) && rune!=8) {
        return FRSelectionRevision(s)|(s&FR_SEL_FLAGS)|FR_SEL_PENDING;
    }
    uint64_t flags=FR_SEL_KNOWN|(rune==8?FR_SEL_WANT:0);
    return (s&FR_SEL_FLAGS)==flags?s:FRSelectionRevision(s)|flags;
}
static inline uint64_t FRSelectionTransition(uint64_t s) {
    return FRSelectionRevision(s)|(s&FR_SEL_FLAGS)|((s&FR_SEL_WANT)?FR_SEL_PENDING:0);
}
static inline uint64_t FRSelectionBeginReload(uint64_t s) {
    return FRSelectionTransition(s)|FR_SEL_BUSY;
}
static inline uint64_t FRSelectionEndReload(uint64_t s) {
    return FRSelectionRevision(s)|((s&FR_SEL_FLAGS)&~FR_SEL_BUSY);
}
static inline bool FRSelectionCanRestore(uint64_t s) {
    return (s&(FR_SEL_WANT|FR_SEL_PENDING|FR_SEL_BUSY))==(FR_SEL_WANT|FR_SEL_PENDING);
}
static inline bool FRSelectionNeedsRestore(uint64_t s,int currentRune) {
    if((s&(FR_SEL_WANT|FR_SEL_BUSY))!=FR_SEL_WANT)return false;
    return (s&FR_SEL_PENDING)!=0 || currentRune!=8;
}
static inline uint64_t FRSelectionClaim(uint64_t s) {
    return FRSelectionRevision(s)|(s&FR_SEL_FLAGS)|FR_SEL_BUSY;
}
static inline uint64_t FRSelectionFinish(uint64_t s,bool success) {
    return FRSelectionRevision(s)|((s&FR_SEL_FLAGS)&~(FR_SEL_BUSY|(success?FR_SEL_PENDING:0)));
}
#endif
