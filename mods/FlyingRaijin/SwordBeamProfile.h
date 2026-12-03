#ifndef FR_SWORD_BEAM_PROFILE_H
#define FR_SWORD_BEAM_PROFILE_H
/* Optional Master Sword Beam (PlayerBeam) runtime discovery & LiveActor::calc
 * linkage for BotW 1.9.0 guest build cd57b23fa4bbad65803d9788c01821ee.
 * A mismatch MUST NOT reject core FlyingRaijin. Uses ONLY writable data/vtable
 * pointer swaps inside __DMmainW,__img (zero code-page patches).
 *
 * Verified on device:
 *   - Profile table in __DMmainW,__img: 0x1da3f88..0x1da46e8 (59 entries x 0x20)
 *     Entry layout: { const char *name; uint64_t flags; CreateFn create; void *userData; }
 *   - Anchor entry 50 (0x1da45c8): name=="Beam" (0x15f2ad1), create==0x796230.
 *   - Neither profile "Beam" (vtable 0x1c3cc28) nor ActionBase vtable 0x1c8dc18
 *     fires when Link launches a Master Sword Beam on device.
 *   - Every ksys::act::Actor (LiveActor) exposes:
 *       +0x000: vtable (slot 69 = +0x228 is per-frame calc(Actor*), called from 0x151f678)
 *       +0x398: sead::Matrix34f mMtx (+0x3a4=x, +0x3b4=y, +0x3c4=z)
 *       +0x518: uint8_t flags (bit 6 = 0x40 = killed) */
#define FR_PROF_TABLE_RVA          0x1da3f88u
#define FR_PROF_TABLE_END_RVA      0x1da46e8u
#define FR_PROF_ENTRY_SIZE         0x20u
#define FR_PROF_TABLE_COUNT        59u
#define FR_PROF_MAX_ENTRIES        64u
#define FR_PROF_ANCHOR_INDEX       50u /* 0x1da45c8 */
#define FR_PROF_ANCHOR_NAME        "Beam"
#define FR_PROF_ANCHOR_CREATE_RVA  0x796230u

#define FR_MAIN_TEXT_SIZE          0x15a4000u
#define FR_MAIN_DATA_START         0x15a4000u
#define FR_MAIN_DATA_END           0x1ea0000u
#define FR_MAIN_IMG_SIZE           0x1f24000u

#define FR_LIVEACTOR_BASE_VT_RVA   0x1d5caa0u
#define FR_ACTOR_VT_CALC_SLOT      69u   /* +0x228 */
#define FR_DYN_CALC_MAX            16u

#define FR_BEAM_MTX_OFFSET         0x398u
#define FR_BEAM_FLAGS_OFFSET       0x518u
#define FR_BEAM_FLAG_KILLED        0x40u
#endif
