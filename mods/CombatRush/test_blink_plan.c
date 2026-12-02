#include <assert.h>
#include <stdio.h>
#include "BlinkCore.h"
int main(void) {
    BRVec3 targets[]={{150,0,0},{-150,0,0},{0,0,150},{0,0,-150},{90,20,120},{0,10,0}};
    for(unsigned i=0;i<sizeof targets/sizeof targets[0];i++) {
        BRBlinkPlan p;
        assert(brPlanBlink(&p,(BRVec3){0,0,0},targets[i],0.5f));
        assert(p.move && brFiniteVec(p.destination));
        assert(fabsf(p.gap-1.55f)<0.001f);
        assert(fabsf(hypotf(p.destination.x-p.target.x,p.destination.z-p.target.z)-1.55f)<0.001f);
        assert(fabsf(p.destination.y-p.target.y-0.10f)<0.001f);
        assert(p.travel>=0.30f);
        float *m=p.transform.v;
        assert(fabsf(m[0]*m[0]+m[8]*m[8]-1)<0.001f);
        assert(fabsf(m[2]*m[2]+m[10]*m[10]-1)<0.001f);
        assert(fabsf(m[0]*m[2]+m[8]*m[10])<0.001f);
        assert(m[3]==p.destination.x && m[7]==p.destination.y && m[11]==p.destination.z);
    }
    BRBlinkPlan p;
    // Medium enemy (Moblin offset=0.8): stages at 0.8+1.05=1.85m so Hit #1 connects cleanly.
    assert(brPlanBlink(&p,(BRVec3){0,0,0},(BRVec3){12,0,0},0.8f));
    assert(p.move && fabsf(p.gap-1.85f)<0.001f && fabsf(p.destination.x-10.15f)<0.001f);
    // Large enemy (Lynel/Guardian offset=2.2): must NOT clip at 1.5m; stages at 2.2+1.05=3.25m.
    assert(brPlanBlink(&p,(BRVec3){0,0,0},(BRVec3){20,0,0},2.2f));
    assert(p.move && fabsf(p.gap-3.25f)<0.001f && fabsf(p.destination.x-16.75f)<0.001f);
    // Already within CutAfterJust melee range (<= gap+0.30 & |dy|<=0.85): skip dash/warp.
    assert(brPlanBlink(&p,(BRVec3){1,2,3},(BRVec3){2.7f,2.5f,3},0.5f));
    assert(!p.move && p.travel==0 && p.destination.x==1 && p.destination.y==2 && p.destination.z==3);
    // Extreme outlier offset (20m) is sanity-capped at 4.0m radius -> gap=5.05m, still dashes.
    assert(brPlanBlink(&p,(BRVec3){0,0,0},(BRVec3){23,0,0},20));
    assert(p.move && fabsf(p.gap-5.05f)<0.001f && fabsf(p.destination.x-17.95f)<0.001f);
    // Invalid geometry rejected.
    assert(!brPlanBlink(&p,(BRVec3){NAN,0,0},(BRVec3){0,0,0},0.5f));
    assert(!brPlanBlink(&p,(BRVec3){0,0,0},(BRVec3){INFINITY,0,0},0.5f));
    assert(!brPlanBlink(&p,(BRVec3){0,0,0},(BRVec3){1,0,0},-1));
    // Lightning dash duration scaling & ease-out curve.
    assert(brDashDurationNs(2.0f)==UINT64_C(110000000));
    assert(brDashDurationNs(15.0f)>UINT64_C(140000000) && brDashDurationNs(15.0f)<UINT64_C(180000000));
    assert(brDashDurationNs(60.0f)==UINT64_C(250000000));
    assert(brDashEase(0.0f)==0.0f && fabsf(brDashEase(0.5f)-0.75f)<0.001f && brDashEase(1.0f)==1.0f);
    // Multi-frame step interpolation advances monotonically and arrives cleanly at destination.
    assert(brPlanBlink(&p,(BRVec3){0,0,0},(BRVec3){20,0,0},0.8f));
    float prevX=-1.0f;
    for(int step=1;step<=8;step++) {
        BRMatrix34 m;BRVec3 pos;
        assert(brPlanDashStep(&m,&pos,(BRVec3){0,0,0},&p,(float)step/8.0f));
        assert(pos.x>prevX && pos.x<=p.destination.x+0.001f);
        assert(pos.y>=0.0f && pos.y<=0.40f);
        assert(fabsf(m.v[0]*m.v[0]+m.v[8]*m.v[8]-1)<0.001f);
        assert(fabsf(m.v[2]*m.v[2]+m.v[10]*m.v[10]-1)<0.001f);
        prevX=pos.x;
        if(step==8)assert(fabsf(pos.x-p.destination.x)<0.001f && fabsf(pos.y-p.destination.y)<0.001f);
    }
    puts("PASS: lightning TCR dash plans preserve upright orthonormal facing, un-clamped enemy body clearance + 1.05m staging, smooth ease-out stepping, near-range skip, and finite coordinates");
}
