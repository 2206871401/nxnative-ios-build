#ifndef FR_SWORD_BEAM_PROFILE_H
#define FR_SWORD_BEAM_PROFILE_H
/* Optional Master Sword Beam (PlayerBeam) AI Action ABI for BotW 1.9.0 guest
 * build cd57b23fa4bbad65803d9788c01821ee. A mismatch MUST NOT reject core
 * FlyingRaijin. Uses only writable vtable data-pointer hooking (no code-page
 * patches).
 *
 * Verified on device: profile "Beam" (vtable 0x1c3cc28) is not PlayerBeam
 * (beam_calcs stayed 0 during Master Sword throws). The PlayerBeam flight
 * ActionBase class is vtable 0x1c8dc18 (ctor 0xa44258, slot 12 enter_ =
 * 0xa44330, which checks "PlayerBeam" and reads XRotateSpeed/SlowRate/Count).
 * Every ksys::act::ai::ActionBase instance holds Actor* mActor at +0x08 and
 * exposes enter_ (slot 12), leave_ (slot 14), and calc (slot 20). */
#define FR_PBEAM_ACTION_VTABLE_RVA 0x1c8dc18u
#define FR_PBEAM_ACTION_CTOR_RVA   0xa44258u
#define FR_PBEAM_ACTION_ENTER_RVA  0xa44330u
#define FR_PBEAM_VT_ENTER_SLOT     12u /* +0x60: enter_(void *action, void *params) */
#define FR_PBEAM_VT_LEAVE_SLOT     14u /* +0x70: leave_(void *action) */
#define FR_PBEAM_VT_CALC_SLOT      20u /* +0xa0: calc(void *action) */
#define FR_PBEAM_MAIN_TEXT_SIZE    0x15a4000u
#define FR_PBEAM_MAIN_IMG_SIZE     0x1f24000u

#define FR_BEAM_MTX_OFFSET         0x398u
#define FR_BEAM_FLAGS_OFFSET       0x518u
#define FR_BEAM_FLAG_KILLED        0x40u
#endif
