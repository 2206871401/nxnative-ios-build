#ifndef FR_SWORD_BEAM_PROFILE_H
#define FR_SWORD_BEAM_PROFILE_H
/* Optional Master Sword Beam (PlayerBeam) direct LiveActor::calc ABI for
 * BotW 1.9.0 guest build cd57b23fa4bbad65803d9788c01821ee.
 * A mismatch MUST NOT reject core FlyingRaijin. Uses a SINGLE atomic 8-byte
 * pointer swap in writable __DMmainW,__img (zero code-page patches, zero
 * ActorProfile factory hooks).
 *
 * Verified live on device (BotWFlyingRaijin-3.log, 7/7 beams, 0 false hits):
 *   - Actor name (BaseProc mName): "PlayerBeam"
 *   - Actor vtable RVA:            0x1bc3558
 *   - Slot 69 (+0x228) calc RVA:   0xb93184
 *   - Max flight distance (full hearts): ~120.0m
 *   - LiveActor layout: +0x398 mMtx (+0x3a4/+0x3b4/+0x3c4), +0x518 bit 6 killed */
#define FR_PBEAM_VTABLE_RVA        0x1bc3558u
#define FR_PBEAM_CALC_RVA          0xb93184u
#define FR_PBEAM_VT_CALC_SLOT      69u   /* +0x228 */

#define FR_BEAM_MTX_OFFSET         0x398u
#define FR_BEAM_FLAGS_OFFSET       0x518u
#define FR_BEAM_FLAG_KILLED        0x40u
#endif
