#include "policy.h"
#include <assert.h>
#include <stdio.h>

int main(void) {
    Policy p={0};
    for (int t=0;t<3600;t+=5) assert(decide(&p,t,WiFi,Up,0)==Hold);
    assert(decide(&p,3600,WiFi,Down,0)==Hold);
    assert(decide(&p,3605,WiFi,Up,0)==Hold);
    assert(decide(&p,3610,WiFi,Down,0)==Hold);
    assert(decide(&p,3615,WiFi,Unknown,0)==Hold);
    assert(decide(&p,3620,WiFi,Down,0)==Hold);
    assert(decide(&p,3660,WiFi,Down,0)==Hold);
    assert(decide(&p,3665,Hold,Down,0)==Hold);
    assert(decide(&p,3670,WiFi,Down,0)==Hold);
    breakStreak(&p); // external service-order change
    assert(decide(&p,3675,Ethernet,Down,0)==Hold);
    assert(decide(&p,3680,Ethernet,Down,0)==WiFi);

    const int expected[]={30,60,120,240,480,600,600};
    int now=3680, first=Ethernet;
    for (unsigned i=0;i<sizeof(expected)/sizeof(expected[0]);i++) {
        attempted(&p,now);
        first=first==WiFi ? Ethernet : WiFi;
        breakStreak(&p); // our own order change
        assert(p.delay==expected[i] && p.nextAttempt==now+expected[i]);
        for(int t=5;t<expected[i];t+=5)
            assert(decide(&p,now+t,first,t==5 ? Up : Down,0)==Hold);
        now+=expected[i];
        assert(decide(&p,now,first,Down,0)==(first==WiFi ? Ethernet : WiFi));
    }
    attempted(&p,now);
    for(int t=5;t<=60;t+=5) assert(decide(&p,now+t,first,Up,0)==Hold);
    assert(p.delay==600);
    assert(decide(&p,now+65,first,Up,0)==Hold);
    assert(p.delay==0 && p.nextAttempt==0);
    assert(decide(&p,now+70,first,Down,0)==Hold);
    assert(decide(&p,now+75,first,Down,0)!=Hold);
    attempted(&p,now+75);
    assert(p.delay==30);
    for(int t=80;t<1800;t+=5) assert(decide(&p,now+t,Ethernet,Up,0)==Hold);
    Policy c={0};
    for (int t=0;t<3600;t+=5) assert(decide(&c,t,WiFi,Up,1)==Hold);
    assert(decide(&c,3599,WiFi,Up,1)==Hold);
    assert(decide(&c,3600,WiFi,Up,1)==Ethernet);
    triedCable(&c,3615); // Wi-Fi restored after a failed trial
    assert(decide(&c,7214,WiFi,Up,1)==Hold);
    assert(decide(&c,7215,WiFi,Up,1)==Ethernet);
    triedCable(&c,7220);
    assert(decide(&c,7225,WiFi,Down,1)==Hold);
    assert(decide(&c,7230,WiFi,Down,1)==Ethernet);
    assert(decide(&c,7235,Ethernet,Up,1)==Hold);
    assert(decide(&c,7240,WiFi,Up,0)==Hold);
    assert(decide(&c,10839,WiFi,Up,1)==Hold);
    assert(decide(&c,10840,WiFi,Up,0)==Hold);
    assert(decide(&c,10845,WiFi,Unknown,1)==Hold);
    assert(decide(&c,10850,WiFi,Up,1)==Ethernet);
    Policy early={0};
    assert(decide(&early,0,WiFi,Up,1)==Hold);
    assert(decide(&early,5,WiFi,Down,1)==Hold);
    assert(decide(&early,10,WiFi,Down,1)==Ethernet);
    puts("PASS: hourly wired trials, absent link, early Wi-Fi outage, emergency swaps, outage cap and recovery");
}
