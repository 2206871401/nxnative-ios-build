#ifndef FR_TRAVEL_PROFILE_H
#define FR_TRAVEL_PROFILE_H
/* Original movement actions from the working Slide build, plus named climbing
 * and ladder/swimming types recovered through CRC factory -> constructor ->
 * vtable stores in this exact guest. Talking/demo/pause/unknown actions fail
 * closed instead of forcing an action change through an unrelated AI. */
static const unsigned FR_TRAVEL_VTABLES[]={
0x1cd4088u,0x1ccfff8u,0x1cccc30u,0x1cd3c28u,0x1cd0230u,0x1ccf4d0u,0x1cd1e40u,0x1cc9a70u,0x1cc9958u,0x1cd41a0u,0x1cd44e8u,0x1cce9c8u,0x1cd1580u,0x1cd1698u,0x1cc9b88u,0x1cc9ca0u,0x1cd1350u,0x1cd57a0u,0x1cd5e60u,0x1cca688u,0x1ccdb90u,0x1ccf070u,0x1cd3308u,0x1cd3538u
};
/* Native Fall transition is needed for attachment states. Ordinary walking,
 * jumping and falling can use the verified queue without a dormant AI search. */
static inline bool FRNeedsFallReset(unsigned vt) {
    switch(vt) {
        case 0x1cd0230u: /* glider */
        case 0x1cd57a0u: /* climb AI */
        case 0x1cd5e60u: /* ladder AI */
        case 0x1cca688u: /* climb rest */
        case 0x1ccdb90u: /* hang/wall catch */
        case 0x1ccf070u: /* ladder move */
            return true;
        default:return false;
    }
}
#endif
