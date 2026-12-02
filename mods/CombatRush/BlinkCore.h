// Native warp destination & sprint-blink dash planning for TCR Flurry Rush.
// World/physics commits stay in the game's synchronized QueueWarp API; the
// final ~0.95m lunge and strike placement are left to vanilla PlayerCutAfterJust.
#ifndef BOTW_BLINK_CORE_H
#define BOTW_BLINK_CORE_H
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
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
static BRMatrix34 brFacingTransform(BRVec3 pos,BRVec3 target) {
    float dx=target.x-pos.x,dz=target.z-pos.z;
    float horizontal=hypotf(dx,dz);
    float nx=horizontal>0.001f?dx/horizontal:0.0f;
    float nz=horizontal>0.001f?dz/horizontal:1.0f;
    return (BRMatrix34){{nz,0,nx,pos.x,0,1,0,pos.y,-nx,0,nz,pos.z}};
}
static bool brPlanBlink(BRBlinkPlan *out,BRVec3 player,BRVec3 target,float nativeOffset) {
    if(!brFiniteVec(player)||!brFiniteVec(target)||!isfinite(nativeOffset)||nativeOffset<0)return false;
    float dx=target.x-player.x,dz=target.z-player.z;
    // Stage Link cleanly outside the enemy's true body radius (no 1.5m cap
    // that clips into Lynels/Guardians), at +0.95m (~0.60m clear air outside
    // Link's 0.35m capsule) so vanilla CutAfterJust's ~1.4m opening lunge
    // always reaches the enemy's collision boundary and Hit #1/#2 connect
    // cleanly even on lean medium enemies like Moblins.
    // Guard extreme outlier offsets at 4.0m so distant targets still dash.
    float radius=fminf(nativeOffset,4.0f);
    float horizontal=hypotf(dx,dz),gap=radius+0.95f;
    if(!isfinite(horizontal)||!isfinite(gap))return false;
    float nx=horizontal>0.001f?dx/horizontal:0.0f;
    float nz=horizontal>0.001f?dz/horizontal:1.0f;
    float dy=target.y-player.y;
    BRVec3 dest={target.x-nx*gap,target.y+0.10f,target.z-nz*gap};
    // Already right at vanilla CutAfterJust melee range -> no dash/warp needed.
    bool move=horizontal>gap+0.25f || fabsf(dy)>0.85f;
    if(!move)dest=player;
    if(!brFiniteVec(dest))return false;
    *out=(BRBlinkPlan){.before=player,.target=target,.destination=dest,
        .offset=nativeOffset,.gap=gap,.travel=brVecDistance(player,dest),.move=move,
        .transform={{nz,0,nx,dest.x,0,1,0,dest.y,-nx,0,nz,dest.z}}};
    return isfinite(out->travel);
}
static uint64_t brDashDurationNs(float travel) {
    // Wall-clock duration (95ms..190ms, strictly under CutAfterJust's ~200ms
    // pre-slash windup) so Link visually sprints in the TCR lunge posture and
    // arrives right before the opening strike across both 30fps and 60fps.
    if(!isfinite(travel) || travel<=0.0f)return UINT64_C(95000000);
    float ms=80.0f+travel*3.8f;
    if(ms<95.0f)ms=95.0f;
    if(ms>190.0f)ms=190.0f;
    return (uint64_t)(ms*1000000.0f);
}
static float brDashEase(float t) {
    if(!isfinite(t) || t<=0.0f)return 0.0f;
    if(t>=1.0f)return 1.0f;
    float inv=1.0f-t;
    return 1.0f-inv*inv;
}
static bool brPlanDashStep(BRMatrix34 *outTransform,BRVec3 *outPos,
                           BRVec3 start,const BRBlinkPlan *finalPlan,float t) {
    if(!outTransform || !outPos || !finalPlan || !brFiniteVec(start)
       || !brFiniteVec(finalPlan->destination) || !brFiniteVec(finalPlan->target)
       || !isfinite(t))return false;
    float u=brDashEase(t);
    // Subtle 5cm..25cm skim clearance along the dash; settles to exact destination at u=1.
    float lift=fminf(0.25f,fmaxf(0.0f,finalPlan->travel*0.015f))*sinf(3.14159265f*u);
    BRVec3 pos={
        start.x+(finalPlan->destination.x-start.x)*u,
        start.y+(finalPlan->destination.y-start.y)*u+lift,
        start.z+(finalPlan->destination.z-start.z)*u
    };
    if(!brFiniteVec(pos))return false;
    *outPos=pos;
    *outTransform=brFacingTransform(pos,finalPlan->target);
    return true;
}
#endif
