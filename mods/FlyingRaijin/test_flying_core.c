#include "FlyingRaijinCore.h"
#include "TravelProfile.h"
#include <assert.h>
#include <stdio.h>

static FRFrame frame(uint64_t now,float x,float y,float z,uint64_t held) {
    return (FRFrame){.now=now,.session=1,.position={x,y,z},.held=held,
                     .allowed=true,.selected=true};
}
static FRCore initial(void) {
    FRCore s={0};FRUpdate(&s,frame(1,0,0,0,0));return s;
}
static void place(FRCore *s) {
    FRResult r=FRUpdate(s,frame(2,0,0,0,FR_BUTTON_L));
    assert(r.command==FR_PLACE && !s->hasAnchor);
    assert(FRAcknowledgePlacement(s,r.ticket,2,true));
    assert(s->hasAnchor);FRUpdate(s,frame(3,0,0,0,0));
}
int main(void) {
    float input[12]={0,0,1,100,0,1,0,200,-1,0,0,300},output[12];
    assert(FRUprightTransform(output,input,(FRVec3){4,5,6}));
    assert(output[2]==1 && output[8]==-1 && output[3]==4 && output[7]==5 && output[11]==6);
    float wall[12]={1,0,0,0,0,0,1,0,0,-1,0,0};
    assert(FRUprightTransform(output,wall,(FRVec3){0,0,0}));
    assert(output[0]==1 && output[5]==1 && output[10]==1);
    input[0]=NAN;assert(!FRUprightTransform(output,input,(FRVec3){0,0,0}));
    puts("PASS: native warp matrix keeps horizontal facing, removes climb/glide tilt and rejects non-finite transforms");
    FRCore s=initial();place(&s);
    FRResult r=FRUpdate(&s,frame(4,120,160,0,FR_BUTTON_L));
    assert(r.command==FR_QUEUE_WARP); /* exact 200m sphere boundary */
    uint64_t ticket=r.ticket;
    r=FRUpdate(&s,frame(5,120,160,0,FR_BUTTON_L));
    assert(r.command==FR_NONE && s.pending && s.anchor.x==0);
    FRFrame f=frame(6,0,0,0,FR_BUTTON_L);f.syncConfirmed=true;
    f.syncTicket=ticket+1;r=FRUpdate(&s,f);assert(r.command==FR_NONE);
    f.now=7;f.syncTicket=ticket;f.position.x=1;
    r=FRUpdate(&s,f);assert(r.command==FR_NONE); /* wrong readback (>0.50m) */
    f.now=8;f.position.x=0;r=FRUpdate(&s,f);
    assert(r.command==FR_SWAP_CONFIRMED && s.anchor.x==120 && s.anchor.y==160);
    assert(s.created==8 && !s.pending);
    r=FRUpdate(&s,frame(9,0,0,0,FR_BUTTON_L));assert(r.command==FR_NONE);
    FRUpdate(&s,frame(10,0,0,0,0));
    r=FRUpdate(&s,frame(11,0,0,0,FR_BUTTON_L));
    assert(r.command==FR_QUEUE_WARP && r.destination.x==120 && r.destination.y==160);
    puts("PASS: exact 200m 3D radius, passive fresh edge, queue is not success, ticket/readback checks, bidirectional swap");

    s=initial();place(&s);
    r=FRUpdate(&s,frame(FR_LIFETIME_NS+1,0,0,0,0));assert(!r.anchorCleared);
    r=FRUpdate(&s,frame(FR_LIFETIME_NS+2,0,0,0,0));
    assert(r.anchorCleared && !s.hasAnchor && r.reason==FR_REASON_TIME);
    s=initial();place(&s);
    r=FRUpdate(&s,frame(4,0,200.001f,0,FR_BUTTON_L));
    assert(r.anchorCleared && r.reason==FR_REASON_DISTANCE && r.command==FR_PLACE);
    assert(!s.hasAnchor);assert(FRAcknowledgePlacement(&s,r.ticket,4,true));
    assert(s.anchor.y==200.001f);
    puts("PASS: exact 60s lifetime and automatic 200m 3D distance expiry, followed by fresh local placement");

    s=initial();
    assert(!s.hasAnchor);
    r=FRRequestWarpTo(&s,10,(FRVec3){0,0,0},(FRVec3){100,0,0});
    assert(r.command==FR_QUEUE_WARP && s.pending);
    f=frame(11,100.2f,0,0,0);f.syncConfirmed=true;f.syncTicket=r.ticket;
    r=FRUpdate(&s,f);
    assert(r.command==FR_SWAP_CONFIRMED && s.hasAnchor && s.anchor.x==0 && s.created==11);
    assert(FRSetAnchor(&s,20,(FRVec3){50,2,3}) && s.anchor.x==50 && s.created==20);
    puts("PASS: FRRequestWarpTo creates departure retreat anchor on confirmation; FRSetAnchor commits external landing mark");

    s=initial();place(&s);f=frame(4,5,0,0,FR_BUTTON_L);f.allowed=false;
    r=FRUpdate(&s,f);assert(r.command==FR_NONE);
    f.now=5;f.allowed=true;r=FRUpdate(&s,f);assert(r.command==FR_NONE);
    FRUpdate(&s,frame(6,5,0,0,0));r=FRUpdate(&s,frame(7,5,0,0,FR_BUTTON_L));
    assert(r.command==FR_QUEUE_WARP);
    f=frame(8,5,0,0,0);f.allowed=false;r=FRUpdate(&s,f);
    assert(r.cancelOwnedWarp && !s.pending && s.hasAnchor);
    s=initial();f=frame(2,0,0,0,FR_BUTTON_L);f.selected=false;
    r=FRUpdate(&s,f);assert(r.command==FR_NONE);
    f.now=3;f.selected=true;r=FRUpdate(&s,f);assert(r.command==FR_NONE);
    puts("PASS: disabled/unselected edges cannot become deferred skill presses; disabled pending warp requests cancellation");

    s=initial();place(&s);r=FRUpdate(&s,frame(4,10,0,0,FR_BUTTON_L));
    assert(FRRejectQueue(&s,r.ticket));assert(!s.pending && s.hasAnchor);
    FRUpdate(&s,frame(5,10,0,0,0));r=FRUpdate(&s,frame(6,10,0,0,FR_BUTTON_L));
    assert(r.command==FR_QUEUE_WARP);
    for(unsigned i=0;i<FR_MAX_PENDING_TICKS;i++)r=FRUpdate(&s,frame(7+i,10,0,0,0));
    assert(r.cancelOwnedWarp && !s.pending && s.hasAnchor);
    puts("PASS: rejected/timed-out queue retains the original anchor and cannot manufacture a successful swap");

    s=initial();r=FRUpdate(&s,frame(2,0,0,0,FR_BUTTON_L));
    assert(!FRAcknowledgePlacement(&s,r.ticket,2,false));assert(!s.hasAnchor);
    s=initial();place(&s);f=frame(4,NAN,0,0,0);r=FRUpdate(&s,f);
    assert(r.anchorCleared && !s.hasAnchor);
    s=initial();place(&s);f=frame(4,0,0,0,0);f.session=2;r=FRUpdate(&s,f);
    assert(r.anchorCleared && !s.hasAnchor);
    s=initial();place(&s);r=FRUpdate(&s,frame(1,0,0,0,0));
    assert(r.anchorCleared && r.reason==FR_REASON_CLOCK);
    puts("PASS: rejected coordinates, NaN positions, player/scene changes and clock rollback never leave usable stale anchors");

    bool hasAttack=false,hasTalk=false;
    for(unsigned i=0;i<sizeof FR_TRAVEL_VTABLES/sizeof FR_TRAVEL_VTABLES[0];i++) {
        if(FR_TRAVEL_VTABLES[i]==FR_ATTACK_VTABLE)hasAttack=true;
        if(FR_TRAVEL_VTABLES[i]==0x1cd3768u)hasTalk=true;
    }
    assert(hasAttack && !hasTalk);
    assert(FRNeedsFallReset(FR_ATTACK_VTABLE));
    assert(!FRNeedsFallReset(0x1cd4088u) && !FRNeedsFallReset(0x1ccfff8u));
    puts("PASS: TravelProfile allows PlayerAttack with Fall cleanup while keeping PlayerTalk excluded");
    return 0;
}
