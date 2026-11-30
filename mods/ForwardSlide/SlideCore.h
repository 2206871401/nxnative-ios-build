// Input edges and bounded forward velocity. No input synthesis or teleports.
#ifndef BOTW_FORWARD_SLIDE_CORE_H
#define BOTW_FORWARD_SLIDE_CORE_H
#include <stdint.h>
#include <stdbool.h>
#include <string.h>
#include <math.h>

#define FS_CHORD UINT64_C(0x5) /* Nintendo X | A; B is no longer an activation key */
#define FS_CONFLICT UINT64_C(0x2c8) /* Y L R ZR; ZL is allowed for holding/surfing a shield */
#define FS_DURATION_NS UINT64_C(800000000)
#define FS_GROUND_DURATION_NS UINT64_C(300000000)
#define FS_UP_DURATION_NS UINT64_C(400000000)
#define FS_SHIELD_DURATION_NS UINT64_C(600000000)
#define FS_COOLDOWN_NS UINT64_C(180000000)
#define FS_STICK_DEADZONE 0.15f
#define FS_START_SPEED 54.0f  /* +50% over the user-confirmed v0.3 initial request */
#define FS_END_SPEED 20.0f

typedef struct { float x,y,z; } FSVec3;
enum {
    FS_OK=0, FS_NO_INPUT, FS_NOT_FOREGROUND, FS_WRONG_ACTOR,
    FS_NO_WALK_STATE, FS_NO_CHARACTER, FS_AIRBORNE, FS_COMBAT_BUSY,
    FS_CONFLICTING_BUTTON, FS_BAD_NUMBER, FS_FINISHED, FS_BLOCKED,
    FS_TIMING_GAP, FS_COOLDOWN, FS_ACTOR_CHANGED, FS_NO_DIRECTION
};
typedef struct {
    uintptr_t actor;
    uint64_t previous,start,last,blockedSince,cooldownUntil,duration;
    FSVec3 direction,origin,lastPosition;
    bool initialized,latched,active;
} FSCore;
typedef struct {
    FSVec3 velocity;
    float speed,travel;
    unsigned event,reason; // event: 1=start, 2=end, 3=chord refused
    bool apply;
} FSResult;
typedef struct {
    uintptr_t actor;
    uint64_t last,previous,launchAt;
    bool initialized,wasGround,wasSurf,groundLaunch,surfLaunch;
} FSLaunchContext;

static bool fsGroundOrigin(FSLaunchContext *c,uintptr_t actor,uint64_t buttons,
                           bool valid,bool air,bool surf,bool jump,uint64_t now) {
    // X may already have entered a native Jump before this post callback.
    // Recognize that same ground launch, without classifying an arbitrary
    // midair dash as a ground request. No physics/contact flag is fabricated.
    bool same=c->initialized && c->actor==actor;
    bool recent=same && now>=c->last && now-c->last<=UINT64_C(100000000);
    bool ground=valid && !air && !surf;
    if(!same || !valid || !recent){c->groundLaunch=false;c->surfLaunch=false;}
    if(valid && same && (buttons&4u) && !(c->previous&4u)) {
        c->groundLaunch=ground || (recent && c->wasGround && jump && !surf);
        c->surfLaunch=surf || (recent && c->wasSurf && jump);
        c->launchAt=now;
    }
    if(!(buttons&4u)){c->groundLaunch=false;c->surfLaunch=false;}
    if(now>=c->launchAt && now-c->launchAt>UINT64_C(150000000)) {
        c->groundLaunch=false;c->surfLaunch=false;
    }
    bool result=ground || (valid && jump && !surf && c->groundLaunch);
    c->actor=actor;c->last=now;c->previous=buttons;c->wasGround=ground;c->wasSurf=valid && surf;c->initialized=true;
    return result;
}

static bool fsFiniteVec(FSVec3 v) {return isfinite(v.x)&&isfinite(v.y)&&isfinite(v.z);}
static float fsDistanceXZ(FSVec3 a,FSVec3 b) {
    float x=a.x-b.x,z=a.z-b.z;return sqrtf(x*x+z*z);
}
static float fsMeasureTravel(FSCore *c,FSVec3 pos) {
    return c->direction.y>0.5f?fabsf(pos.y-c->origin.y):fsDistanceXZ(pos,c->origin);
}
static bool fsChooseDirection(float magnitude,uint32_t worldYaw,FSVec3 *direction) {
    // These are the game's processed LEFT-stick fields, updated together before
    // the native Player post. World yaw already includes the camera orientation.
    if(!isfinite(magnitude) || magnitude<0 || magnitude>1.5f)return false;
    if(magnitude<=FS_STICK_DEADZONE){*direction=(FSVec3){0,1,0};return true;}
    float angle=(float)((double)worldYaw*(6.2831853071795864769/4294967296.0));
    *direction=(FSVec3){sinf(angle),0,cosf(angle)};return fsFiniteVec(*direction);
}
static FSResult fsStep(FSCore *c,uintptr_t actor,uint64_t buttons,
                       unsigned reason,FSVec3 pos,FSVec3 forward,
                       FSVec3 nativeVelocity,uint64_t now,bool groundOrigin,bool surfOrigin) {
    FSResult out={0};
    if(!c->initialized || c->actor!=actor) {
        bool old=c->active;memset(c,0,sizeof *c);
        c->initialized=true;c->actor=actor;c->previous=buttons;
        c->latched=(buttons&FS_CHORD)==FS_CHORD;
        if(old){out.event=2;out.reason=FS_ACTOR_CHANGED;}
        return out; // Held buttons on launch/load/reconnect cannot start a slide.
    }
    bool chord=(buttons&FS_CHORD)==FS_CHORD;
    // A chord is rearmed as soon as it is broken. A fresh A press while X
    // remains held (or vice versa) is a new intentional request, not auto-repeat.
    if(!chord)c->latched=false;
    bool edge=chord && (c->previous&FS_CHORD)!=FS_CHORD && !c->latched;
    c->previous=buttons;
    if(chord)c->latched=true;
    if(reason==FS_OK && (buttons&FS_CONFLICT))reason=FS_CONFLICTING_BUTTON;
    if(reason==FS_OK && (!fsFiniteVec(pos)||!fsFiniteVec(nativeVelocity)))reason=FS_BAD_NUMBER;
    if(c->active) {
        if(now<c->last || now-c->last>UINT64_C(250000000))reason=FS_TIMING_GAP;
        if(reason==FS_OK && now-c->start>=c->duration)reason=FS_FINISHED;
        if(reason==FS_OK) {
            // Stop pushing into a wall once real player positions stop advancing.
            float progress=(pos.x-c->lastPosition.x)*c->direction.x
                          +(pos.y-c->lastPosition.y)*c->direction.y
                          +(pos.z-c->lastPosition.z)*c->direction.z;
            if(progress>0.008f)c->blockedSince=now;
            if(now-c->start>UINT64_C(150000000) && now-c->blockedSince>UINT64_C(180000000))
                reason=FS_BLOCKED;
        }
        if(reason!=FS_OK) {
            out.event=2;out.reason=reason;out.travel=fsFiniteVec(pos)?fsMeasureTravel(c,pos):0;
            c->active=false;c->cooldownUntil=now+FS_COOLDOWN_NS;
            if(reason==FS_NO_INPUT || reason==FS_NOT_FOREGROUND)c->latched=true;
            return out; // Native movement owns the next velocity, including gravity.
        }
    } else if(edge) {
        if(reason==FS_OK && now<c->cooldownUntil)reason=FS_COOLDOWN;
        bool vertical=forward.x==0 && forward.z==0 && forward.y>0.5f;
        float norm=vertical?forward.y*forward.y:forward.x*forward.x+forward.z*forward.z;
        if(reason==FS_OK && (!fsFiniteVec(forward)||norm<0.0625f||norm>4.0f
            || (!vertical && forward.y!=0)))reason=FS_BAD_NUMBER;
        if(reason!=FS_OK){out.event=3;out.reason=reason;return out;}
        float inverse=1.0f/sqrtf(norm);
        c->direction=vertical?(FSVec3){0,1,0}:(FSVec3){forward.x*inverse,0,forward.z*inverse};
        c->duration=vertical?FS_UP_DURATION_NS:surfOrigin?FS_SHIELD_DURATION_NS:
            groundOrigin?FS_GROUND_DURATION_NS:FS_DURATION_NS;
        c->origin=c->lastPosition=pos;c->start=c->last=c->blockedSince=now;
        c->active=true;out.event=1;
    }
    if(reason==FS_NO_INPUT || reason==FS_NOT_FOREGROUND)c->latched=true;
    if(!c->active)return out;
    float t=(float)(now-c->start)/(float)c->duration;
    out.speed=FS_START_SPEED+(FS_END_SPEED-FS_START_SPEED)*t;
    out.velocity=c->direction.y>0.5f?(FSVec3){0,out.speed,0}
        :(FSVec3){c->direction.x*out.speed,nativeVelocity.y,c->direction.z*out.speed};
    out.travel=fsMeasureTravel(c,pos);out.apply=true;
    c->last=now;c->lastPosition=pos;return out;
}
#endif
