// Native warp destination planning. World/physics commits stay in the game's API.
#ifndef BOTW_BLINK_CORE_H
#define BOTW_BLINK_CORE_H
#include <math.h>
#include <stdbool.h>
typedef struct { float x,y,z; } BRVec3;
typedef struct { float v[12]; } BRMatrix34;
typedef struct {
    BRVec3 before,target,destination;
    BRMatrix34 transform;
    float gap,travel;
    bool move;
} BRBlinkPlan;
static bool brFiniteVec(BRVec3 p) {return isfinite(p.x)&&isfinite(p.y)&&isfinite(p.z);}
static float brVecDistance(BRVec3 a,BRVec3 b) {
    return hypotf(hypotf(a.x-b.x,a.z-b.z),a.y-b.y);
}
static bool brPlanBlink(BRBlinkPlan *out,BRVec3 player,BRVec3 target,float nativeOffset) {
    if(!brFiniteVec(player)||!brFiniteVec(target)||!isfinite(nativeOffset)||nativeOffset<0)return false;
    float dx=target.x-player.x,dz=target.z-player.z;
    // This is only local placement clearance. A large native AS offset must
    // never turn a distant marked actor into an "already near" decision.
    float horizontal=hypotf(dx,dz),gap=fminf(nativeOffset+0.75f,1.5f);
    if(!isfinite(horizontal)||!isfinite(gap))return false;
    float nx=horizontal>0.001f?dx/horizontal:0.0f;
    float nz=horizontal>0.001f?dz/horizontal:1.0f;
    BRVec3 dest={target.x-nx*gap,target.y+0.05f,target.z-nz*gap};
    // A player already at the native approach offset can simply attack.
    bool move=horizontal>gap+0.15f || fabsf(target.y-player.y)>0.75f;
    if(!move)dest=player;
    if(!brFiniteVec(dest))return false;
    *out=(BRBlinkPlan){.before=player,.target=target,.destination=dest,.gap=gap,
        .travel=brVecDistance(player,dest),.move=move,
        .transform={{nz,0,nx,dest.x,0,1,0,dest.y,-nx,0,nz,dest.z}}};
    return isfinite(out->travel);
}
#endif
