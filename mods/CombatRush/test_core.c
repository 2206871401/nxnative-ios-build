#include <assert.h>
#include <stdio.h>
#include "CombatCore.h"
typedef struct { bool valid,graph,alive,existing,success,queued;BRMark mark;unsigned begin,clear,rush,event,graphCalls; } Mock;
static Mock m;
static bool target(void *p,BRMark *out){(void)p;*out=m.mark;return m.valid;}
static bool graph(void *p){(void)p;m.graphCalls++;return m.graph;}
static bool begin(void *p){(void)p;m.begin++;m.alive=true;return !m.existing;}
static bool alive(void *p){(void)p;return m.alive;}
static void clear(void *p){(void)p;m.clear++;m.alive=false;}
static unsigned rush(void *p,const BRMark *mark){(void)p;assert(mark->unit==m.mark.unit && mark->id==m.mark.id);m.rush++;return m.success?(m.queued?BR_REQUEST_PENDING:BR_REQUEST_EXECUTED):BR_REQUEST_FAILED;}
static void event(unsigned e){m.event=e;}
static const BROps ops={target,graph,begin,alive,clear,rush,event};
static BRCore c;static uint64_t t;
static bool step(uint64_t buttons,bool fresh){t+=10000000;return brStep(&c,&ops,NULL,(void *)0x1234,buttons,t,fresh);}
static void reset(void){memset(&m,0,sizeof m);memset(&c,0,sizeof c);t=1000000000;m.valid=m.graph=m.success=true;m.mark=(BRMark){0x5000,19};assert(!step(0,true));}
int main(void){
    reset();m.queued=true;assert(step(BR_CHORD,true));assert(!step(BR_ZL,true));
    assert(step(BR_ZL|BR_Y,true));assert(!c.armed && m.rush==1 && m.event==BR_REQUEST_QUEUED);
    reset();assert(!step(BR_ZL|0x80,true));assert(!c.armed && !m.begin);
    reset();assert(step(BR_CHORD,true));
    assert(c.armed && c.awaitRelease && !m.clear && !m.rush);
    assert(!step(BR_CHORD,true));assert(!step(BR_Y,true));assert(c.awaitRelease);
    assert(!step(0,true));assert(c.armed && !c.awaitRelease); // ZL may be released
    assert(step(BR_Y,true));assert(m.rush==1 && !c.armed);

    reset();assert(step(BR_CHORD,true));assert(!step(0,true));
    t+=BR_TIMEOUT_NS;assert(!step(0,true));
    assert(c.armed && c.hadMark && c.slowFinished && !c.ownsSlow && m.clear==1);
    for(int i=0;i<100;i++)assert(!step(0,true));
    assert(c.armed && m.begin==1 && m.clear==1); // no automatic slow restart
    assert(step(BR_Y,true));assert(m.rush==1 && !c.armed && m.clear==1);

    reset();assert(step(BR_CHORD,true));assert(!step(0,true));m.alive=false;
    assert(!step(0,true));assert(c.armed && c.slowFinished && m.clear==1 && m.event==BR_SLOW_FINISHED);
    assert(step(BR_Y,true));assert(m.rush==1 && m.clear==1);

    reset();assert(step(BR_CHORD,true));assert(!step(0,true));
    t+=BR_TIMEOUT_NS;assert(!step(0,true));assert(!step(BR_B,true));
    assert(!c.armed && m.event==BR_CANCEL && m.clear==1);
    reset();assert(step(BR_CHORD,true));assert(!step(BR_ZL|BR_B,true));
    assert(c.awaitRelease && !m.clear);assert(!step(0,true));assert(!step(BR_B,true));
    assert(!c.armed && m.clear==1);

    reset();m.valid=false;m.graph=false;assert(step(BR_CHORD,true));
    assert(!step(0,true));assert(!step(BR_Y,true));assert(m.event==BR_NO_TARGET && c.armed && !m.rush);
    t+=BR_TIMEOUT_NS;assert(!step(0,true));assert(!c.armed && m.clear==1 && m.event==BR_EXPIRED);
    reset();m.valid=false;assert(step(BR_CHORD,true));assert(!step(0,true));
    m.valid=true;assert(!step(0,true));assert(c.hadMark);
    t+=BR_TIMEOUT_NS;assert(!step(0,true));assert(c.armed && c.slowFinished);
    assert(step(BR_Y,true));assert(m.rush==1);

    reset();assert(step(BR_CHORD,true));assert(!step(0,true));m.mark.id++;
    assert(!step(BR_Y,true));assert(!c.armed && m.event==BR_TARGET_CHANGED && m.clear==1 && !m.rush);
    reset();assert(step(BR_CHORD,true));assert(!step(0,true));t+=BR_TIMEOUT_NS;
    assert(!step(0,true));m.valid=false;assert(!step(0,true));
    assert(!c.armed && m.event==BR_TARGET_CHANGED && m.clear==1);
    reset();assert(step(BR_CHORD,true));assert(!step(0,false));assert(!c.armed && m.clear==1);

    reset();m.existing=true;assert(step(BR_CHORD,true));assert(!step(0,true));m.alive=false;
    assert(!step(0,true));assert(c.armed && c.slowFinished && !m.clear);
    assert(!step(BR_B,true));assert(!c.armed && !m.clear);
    reset();m.graph=false;assert(step(BR_CHORD,true));assert(!step(0,true));
    assert(!step(BR_Y,true));assert(m.event==BR_NO_GRAPH && c.armed && !m.rush);
    reset();m.success=false;assert(step(BR_CHORD,true));assert(!step(0,true));
    assert(!step(BR_Y,true));assert(!c.armed && m.event==BR_RUSH_FAILED && m.clear==1);
    reset();assert(step(BR_CHORD,true));brCancel(&c,&ops,NULL,BR_LEAVE);
    assert(!c.armed && m.clear==1);
    puts("PASS: stored readiness survives ZL release and native/real-time slow expiry; owned cleanup once, no restart, fresh Y without ZL, initial B/Y release handshake, B cancel, missing/late/dead/changed target, graph/state/input guards");
}
