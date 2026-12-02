// Native warp destination planning for hybrid TCR Flurry Rush approach.
// World/physics commits stay in the game's API; the final ~1.75m lunge and
// strike placement are left to vanilla PlayerCutAfterJust.
#ifndef BOTW_BLINK_CORE_H
#define BOTW_BLINK_CORE_H
#include <math.h>
#include <stdbool.h>
typedef struct { float x,y,z; } BRVec3;
typedef struct { float v[12]; } BRMatrix34;
typedef struct {
    BRVec3 before,target,destination;
    BRMatrix34 transform;
    float offset,gap,travel;
    bool move;
} BRBlinkPlan;
static bool brFiniteVec(BRVec3 p) {return isfinite(p.x)&&isfinite(p.y)&&isfinite(p.z);}
static float brVecDistance(BRVec3 a,BRVec3 b) {
    return hypotf(hypotf(a.x-b.x,a.z-b.z),a.y-b.y);
}
static bool brPlanBlink(BRBlinkPlan *out,BRVec3 player,BRVec3 target,float nativeOffset) {
    if(!brFiniteVec(player)||!brFiniteVec(target)||!isfinite(nativeOffset)||nativeOffset<0)return false;
    float dx=target.x-player.x,dz=target.z-player.z;
    // Stage Link outside the enemy's real body radius (removing the old 1.5m
    // cap that clipped into Lynels/Moblins/Guardians), at vanilla
    // PlayerCutAfterJust's ~1.75m approach zone so the native lunge + collision
    // stop lands Link at the exact vanilla TCR Flurry Rush strike position.
    // Guard extreme outlier offsets at 4.0m so distant targets still warp.
    float radius=fminf(nativeOffset,4.0f);
    float horizontal=hypotf(dx,dz),gap=radius+1.75f;
    if(!isfinite(horizontal)||!isfinite(gap))return false;
    float nx=horizontal>0.001f?dx/horizontal:0.0f;
    float nz=horizontal>0.001f?dz/horizontal:1.0f;
    float dy=target.y-player.y;
    BRVec3 dest={target.x-nx*gap,target.y+0.10f,target.z-nz*gap};
    // Already within vanilla PlayerCutAfterJust's natural lunge range -> no warp.
    bool move=horizontal>gap+0.50f || fabsf(dy)>1.0f;
    if(!move)dest=player;
    if(!brFiniteVec(dest))return false;
    *out=(BRBlinkPlan){.before=player,.target=target,.destination=dest,
        .offset=nativeOffset,.gap=gap,.travel=brVecDistance(player,dest),.move=move,
        .transform={{nz,0,nx,dest.x,0,1,0,dest.y,-nx,0,nz,dest.z}}};
    return isfinite(out->travel);
}
#endif
