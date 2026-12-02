#include <assert.h>
#include <stdio.h>
#include "BlinkCore.h"
int main(void) {
    BRVec3 targets[]={{150,0,0},{-150,0,0},{0,0,150},{0,0,-150},{90,20,120},{0,10,0}};
    for(unsigned i=0;i<sizeof targets/sizeof targets[0];i++) {
        BRBlinkPlan p;
        assert(brPlanBlink(&p,(BRVec3){0,0,0},targets[i],0.5f));
        assert(p.move && brFiniteVec(p.destination));
        assert(fabsf(p.gap-2.25f)<0.001f);
        assert(fabsf(hypotf(p.destination.x-p.target.x,p.destination.z-p.target.z)-2.25f)<0.001f);
        assert(fabsf(p.destination.y-p.target.y-0.10f)<0.001f);
        assert(p.travel>=0.50f);
        float *m=p.transform.v;
        assert(fabsf(m[0]*m[0]+m[8]*m[8]-1)<0.001f);
        assert(fabsf(m[2]*m[2]+m[10]*m[10]-1)<0.001f);
        assert(fabsf(m[0]*m[2]+m[8]*m[10])<0.001f);
        assert(m[3]==p.destination.x && m[7]==p.destination.y && m[11]==p.destination.z);
    }
    BRBlinkPlan p;
    // Large enemy (e.g. Lynel/Guardian offset=2.2): must NOT clip at 1.5m; stages at 2.2+1.75=3.95m.
    assert(brPlanBlink(&p,(BRVec3){0,0,0},(BRVec3){20,0,0},2.2f));
    assert(p.move && fabsf(p.gap-3.95f)<0.001f && fabsf(p.destination.x-16.05f)<0.001f);
    // Already within CutAfterJust natural lunge range (<= gap+0.50 & |dy|<=1.0): skip warp.
    assert(brPlanBlink(&p,(BRVec3){1,2,3},(BRVec3){3.5f,2.6f,3},0.5f));
    assert(!p.move && p.travel==0 && p.destination.x==1 && p.destination.y==2 && p.destination.z==3);
    // Extreme outlier offset (20m) is sanity-capped at 4.0m radius -> gap=5.75m, still warps.
    assert(brPlanBlink(&p,(BRVec3){0,0,0},(BRVec3){23,0,0},20));
    assert(p.move && fabsf(p.gap-5.75f)<0.001f && fabsf(p.destination.x-17.25f)<0.001f);
    // Invalid geometry rejected.
    assert(!brPlanBlink(&p,(BRVec3){NAN,0,0},(BRVec3){0,0,0},0.5f));
    assert(!brPlanBlink(&p,(BRVec3){0,0,0},(BRVec3){INFINITY,0,0},0.5f));
    assert(!brPlanBlink(&p,(BRVec3){0,0,0},(BRVec3){1,0,0},-1));
    puts("PASS: hybrid TCR warp plans preserve upright orthonormal facing, un-clamped enemy body clearance + 1.75m CutAfterJust staging, near-range skip, and finite coordinates");
}
