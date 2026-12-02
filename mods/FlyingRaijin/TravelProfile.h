#ifndef FR_TRAVEL_PROFILE_H
#define FR_TRAVEL_PROFILE_H
/* Original movement actions from the working Slide build, plus named climbing,
 * ladder/swimming, and melee attack (PlayerAttack) types verified in this exact
 * guest. Talking/demo/pause/unknown actions fail closed instead of forcing an
 * action change through an unrelated AI. */
#define FR_ATTACK_VTABLE 0x1cd5200u
#define FR_ATTACK_ENTER_RVA 0xca2600u
static const unsigned FR_TRAVEL_VTABLES[]={
0x1cd4088u,0x1ccfff8u,0x1cccc30u,0x1cd3c28u,0x1cd0230u,0x1ccf4d0u,0x1cd1e40u,0x1cc9a70u,0x1cc9958u,0x1cd41a0u,0x1cd44e8u,0x1cce9c8u,0x1cd1580u,0x1cd1698u,0x1cc9b88u,0x1cc9ca0u,0x1cd1350u,0x1cd57a0u,0x1cd5e60u,0x1cca688u,0x1ccdb90u,0x1ccf070u,0x1cd3308u,0x1cd3538u,FR_ATTACK_VTABLE
};
/* Native Fall transition is needed for attachment and melee-attack states so
 * native leave_ cleans up climb/glider/weapon hitboxes and flurry-rush state
 * before queuing the warp. Ordinary walking/jumping/falling queue directly. */
static inline bool FRNeedsFallReset(unsigned vt) {
    switch(vt) {
        case 0x1cd0230u: /* glider */
        case 0x1cd57a0u: /* climb AI */
        case 0x1cd5e60u: /* ladder AI */
        case 0x1cca688u: /* climb rest */
        case 0x1ccdb90u: /* hang/wall catch */
        case 0x1ccf070u: /* ladder move */
        case FR_ATTACK_VTABLE: /* PlayerAttack: combo/jump/spin/dash slash & flurry rush */
            return true;
        default:return false;
    }
}
#endif
