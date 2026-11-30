#include <assert.h>
#include <stdio.h>
#include "BlinkCore.h"
int main(void) {
    BRVec3 targets[]={{150,0,0},{-150,0,0},{0,0,150},{0,0,-150},{90,20,120},{0,10,0}};
    for(unsigned i=0;i<sizeof targets/sizeof targets[0];i++) {
        BRBlinkPlan p;
        assert(brPlanBlink(&p,(BRVec3){0,0,0},targets[i],0.5f));
        assert(p.move && brFiniteVec(p.destination));
        assert(fabsf(hypotf(p.destination.x-p.target.x,p.destination.z-p.target.z)-1.25f)<0.001f);
        assert(fabsf(p.destination.y-p.target.y-0.05f)<0.001f);
        float *m=p.transform.v;
        assert(fabsf(m[0]*m[0]+m[8]*m[8]-1)<0.001f);
        assert(fabsf(m[2]*m[2]+m[10]*m[10]-1)<0.001f);
        assert(fabsf(m[0]*m[2]+m[8]*m[10])<0.001f);
        assert(m[3]==p.destination.x && m[7]==p.destination.y && m[11]==p.destination.z);
    }
    BRBlinkPlan p;
    assert(brPlanBlink(&p,(BRVec3){1,2,3},(BRVec3){1.3f,2,3},0.5f));
    assert(!p.move && p.travel==0);
    assert(brPlanBlink(&p,(BRVec3){0,0,0},(BRVec3){23,0,0},20));
    assert(p.move && fabsf(p.destination.x-21.5f)<0.001f);
    assert(!brPlanBlink(&p,(BRVec3){NAN,0,0},(BRVec3){0,0,0},0.5f));
    assert(!brPlanBlink(&p,(BRVec3){0,0,0},(BRVec3){INFINITY,0,0},0.5f));
    assert(!brPlanBlink(&p,(BRVec3){0,0,0},(BRVec3){1,0,0},-1));
    puts("PASS: native warp plans preserve upright orthonormal facing, target approach clearance and finite coordinates in all horizontal quadrants/elevated/vertical cases; near target skips movement; invalid geometry rejected");
}
