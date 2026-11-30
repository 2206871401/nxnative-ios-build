#include "SlideCore.h"
#include <assert.h>
#include <stdio.h>
static FSVec3 pos={0,2,0},front={0,0,1},native={1,-2,3};
static FSCore core;
static uint64_t now=1000000000;
static bool ground=false,surf=false;
static FSResult step(uint64_t buttons,unsigned reason) {
    FSResult r=fsStep(&core,1,buttons,reason,pos,front,native,now,ground,surf);
    now+=16666667;return r;
}
static void reset(void) {memset(&core,0,sizeof core);now=1000000000;pos=(FSVec3){0,2,0};front=(FSVec3){0,0,1};ground=surf=false;}
int main(void) {
    reset();assert(!step(5,0).apply);assert(!step(5,0).apply);step(0,0);
    FSResult r=step(5,0);assert(r.event==1 && r.apply);
    assert(r.velocity.z==54 && r.velocity.x==0 && r.velocity.y==-2);
    float first=r.speed;
    for(int i=0;i<48;i++){pos.z+=0.3f;r=step(5,0);if(r.apply)assert(r.speed<=first && r.speed>=20);}
    assert(r.event==2 && r.reason==FS_FINISHED && !r.apply);
    for(int i=0;i<20;i++)assert(!step(5,0).apply);
    step(0,0);assert(step(5,0).event==1);
    puts("PASS: held-on-launch guard, X+A edge, release/rearm, deceleration and 0.80-second duration");
    for(unsigned reason=FS_NO_INPUT;reason<=FS_BAD_NUMBER;reason++) {
        reset();step(0,0);r=step(5,reason);assert(!r.apply && r.event==3);
        step(0,0);r=step(5,0);assert(r.apply);r=step(5,reason);assert(!r.apply && !core.active);
    }
    puts("PASS: unavailable input, inactive, invalid actor/action/controller and combat cancel/refusal");
    reset();step(0,0);r=step(5|0x100,0);assert(r.apply);
    reset();step(0,0);step(5,0);r=step(5|8,0);assert(!r.apply && r.reason==FS_CONFLICTING_BUTTON);
    reset();step(0,0);step(5,0);for(int i=0;i<16 && core.active;i++)r=step(5,0);
    assert(!core.active && r.reason==FS_BLOCKED);
    puts("PASS: battle key conflicts and actual-position wall/stall stop");
    reset();step(0,0);front=(FSVec3){-3,0,0};assert(step(5,0).reason==FS_BAD_NUMBER);
    reset();step(0,0);front=(FSVec3){-1,0,0};r=step(5,0);assert(r.velocity.x==-54 && r.velocity.z==0);
    front=(FSVec3){0,0,1};pos.x-=1;r=step(5,0);assert(r.velocity.x<0 && r.velocity.z==0);
    now+=300000000;r=step(5,0);assert(!r.apply && r.reason==FS_TIMING_GAP);
    reset();step(0,0);front.x=NAN;assert(step(5,0).reason==FS_BAD_NUMBER);
    puts("PASS: forward direction fixed at activation, invalid floats and pause cancellation");
    reset();step(0,0);assert(step(5|4,0).apply);
    puts("PASS: X+A remains available while the ordinary jump button X is held");
    reset();step(0,0);step(2,0);assert(step(7,0).apply);
    puts("PASS: holding B to run, then pressing X+A forms the new activation edge");
    reset();step(0,0);for(int i=0;i<10;i++)assert(!step(3,0).apply);
    assert(!core.active);step(0,0);step(4,0);assert(step(5,0).apply);
    reset();step(0,0);step(1,0);assert(step(5,0).apply);
    puts("PASS: old A+B no longer activates; either order of X and A can form the new chord");
    reset();step(0,0);step(0x100,0);assert(step(0x105,0).apply);
    puts("PASS: ZL can remain held with X+A");
    reset();assert(!step(4,0).apply);assert(step(5,0).apply);
    for(int i=0;i<48;i++){pos.z+=0.3f;step(5,0);}
    now+=200000000;step(4,0);assert(step(5,0).event==1);
    puts("PASS: holding X at initialization and repeatedly tapping A after the window/cooldown produces fresh requests");
    reset();step(1,0);assert(step(5,0).apply);
    for(int i=0;i<48;i++){pos.z+=0.3f;step(5,0);}
    now+=200000000;step(1,0);assert(step(5,0).event==1);
    puts("PASS: releasing X alone while keeping A held rearms; a fully held chord still never auto-repeats");
    FSVec3 chosen;
    assert(fsChooseDirection(0,0,&chosen) && chosen.x==0 && chosen.y==1 && chosen.z==0);
    assert(fsChooseDirection(FS_STICK_DEADZONE,0x40000000,&chosen) && chosen.y==1);
    assert(fsChooseDirection(1,0x40000000,&chosen) && fabsf(chosen.x-1)<0.00001f && fabsf(chosen.z)<0.00001f);
    assert(!fsChooseDirection(NAN,0,&chosen));assert(!fsChooseDirection(-1,0,&chosen));
    assert(!fsChooseDirection(2,0,&chosen));
    puts("PASS: native left-stick magnitude deadzone selects world-up; world-yaw conversion and invalid-field refusal");
    reset();step(0,0);front=(FSVec3){0,1,0};r=step(5,0);
    assert(r.apply && r.velocity.x==0 && r.velocity.y==54 && r.velocity.z==0);
    uint64_t start=core.start;
    front=(FSVec3){1,0,0}; // changing stick after the edge must not redirect this dash
    for(int i=1;i<=39;i++) {
        now=start+(uint64_t)i*10000000;pos.y+=0.25f;
        r=fsStep(&core,1,5,FS_OK,pos,front,native,now,ground,surf);
        assert(r.apply && core.active && r.velocity.x==0 && r.velocity.z==0 && r.velocity.y>=20);
    }
    now=start+400000000;pos.y+=0.25f;
    r=fsStep(&core,1,5,FS_OK,pos,front,native,now,ground,surf);
    assert(!r.apply && !core.active && r.event==2 && r.reason==FS_FINISHED && r.travel>9);
    puts("PASS: vertical dash locks world-up, measures vertical progress, remains active through 0.39 seconds and ends at 0.40 seconds");
    reset();step(0,0);front=(FSVec3){0,1,0};step(5,0);
    for(int i=0;i<20 && core.active;i++)r=step(5,0);
    assert(!core.active && r.reason==FS_BLOCKED);
    puts("PASS: upward dash stops its propulsion when actual vertical progress is blocked");
    for(unsigned mode=0;mode<4;mode++) {
        reset();ground=mode==0;surf=mode==2;front=mode==3?(FSVec3){0,1,0}:(FSVec3){0,0,1};
        step(0,FS_OK);r=step(5,FS_OK);uint64_t limit=core.duration,begin=core.start;
        assert(limit==(mode==0?300000000:mode==1?800000000:mode==2?600000000:400000000));
        ground=!ground;surf=!surf; // mid-dash classification changes must not change duration
        for(uint64_t elapsed=10000000;elapsed<limit;elapsed+=10000000) {
            now=begin+elapsed;pos.y+=0.2f;pos.z+=0.2f;
            r=fsStep(&core,1,5,FS_OK,pos,front,native,now,ground,surf);
            assert(r.apply && core.duration==limit && r.speed>=20);
        }
        now=begin+limit;pos.y+=0.2f;pos.z+=0.2f;
        r=fsStep(&core,1,5,FS_OK,pos,front,native,now,ground,surf);
        assert(!r.apply && r.event==2 && r.reason==FS_FINISHED);
    }
    puts("PASS: exact ground 0.30s / air 0.80s / shield 0.60s / up 0.40s; duration locked across state changes");
    FSLaunchContext origin={0};uint64_t tick=1000000000;
    assert(fsGroundOrigin(&origin,1,0,true,false,false,false,tick));
    assert(fsGroundOrigin(&origin,1,4,true,true,false,true,tick+16000000));
    assert(fsGroundOrigin(&origin,1,5,true,true,false,true,tick+32000000));
    assert(!fsGroundOrigin(&origin,1,5,true,true,false,true,tick+180000000));
    puts("PASS: X-before-A ground launch retains ground origin briefly, while a delayed midair chord uses air duration");
    memset(&origin,0,sizeof origin);
    assert(!fsGroundOrigin(&origin,1,0,true,false,true,false,tick));
    assert(!fsGroundOrigin(&origin,1,4,true,true,false,true,tick+16000000) && origin.surfLaunch);
    assert(!fsGroundOrigin(&origin,1,5,true,true,false,true,tick+32000000) && origin.surfLaunch);
    fsGroundOrigin(&origin,1,5,false,true,false,true,tick+48000000);assert(!origin.surfLaunch);
    puts("PASS: fresh shield-jump origin is distinct from ground; invalid context resets the timing origin");
    return 0;
}
