// No SystemConfiguration, files, real sockets, or root authority in this test.
#import <Foundation/Foundation.h>
#include <assert.h>
#include "policy.h"
typedef enum { Unchanged, Committed, Applied } Outcome;
static NSDictionary *order, *saved;
static BOOL badJournal, badRollback;
static int writes;
static Outcome commit;
static int firstPath(NSDictionary *config) {
    return [config[@"ids"][0] isEqual:[config[@"order"] firstObject]] ? Ethernet : WiFi;
}
static NSDictionary *readOrder(void) { return order; }
static BOOL record(NSDictionary *value) { if (badJournal) return NO; saved=value; return YES; }
static Outcome replaceOrder(NSDictionary *before, NSDictionary *after) {
    if (![before isEqual:order]) return Unchanged;
    BOOL rollback=[after isEqual:saved];
    if (rollback && badRollback) return Unchanged;
    Outcome result=rollback ? Applied : commit;
    if (result!=Unchanged) { writes++; order=after; }
    return result;
}
static void report(NSString *message) { (void)message; }
static BOOL trialResult;
static BOOL verifyCable(void) {
    assert(saved.count && firstPath(order)==Ethernet);
    return trialResult;
}
#include "transaction.h"

int main(void) {
    @autoreleasepool {
        NSDictionary *original=@{@"ids":@[@"lan",@"wifi"], @"location":@"home",
                                @"order":@[@"wifi",@"bridge",@"lan",@"vpn"]};
        NSDictionary *backup=swapped(original);
        NSArray *expect=@[@"lan",@"bridge",@"wifi",@"vpn"];
        assert([backup[@"order"] isEqual:expect] && [swapped(backup) isEqual:original]);
        order=original; commit=Applied;
        // Even during a complete outage, exactly one swap per backoff window.
        Policy p={0};
        for (int t=0;t<=100;t+=5) {
            int target=decide(&p,t,firstPath(order),Down,1);
            if (target!=Hold) {
                assert(t==5 || t==35 || t==95);
                assert(switchTo(order,target,NO));
                attempted(&p,t);
                breakStreak(&p);
            }
            assert(writes==(t>=5)+(t>=35)+(t>=95));
        }
        assert([order isEqual:backup] && !saved.count);
        assert(!switchTo(original,Ethernet,NO) && [order isEqual:backup]); // stale snapshot
        assert(switchTo(backup,WiFi,NO) && [order isEqual:original] && !saved.count);
        // Trial failure restores Wi-Fi; a failed rollback stays recoverable.
        assert(!switchTo(original,Ethernet,YES) && [order isEqual:original] && !saved.count);
        badRollback=YES;
        assert(!switchTo(original,Ethernet,YES) && [order isEqual:backup] && saved.count);
        badRollback=NO;
        assert(reconcile(saved) && [order isEqual:original] && !saved.count);
        trialResult=YES;
        assert(switchTo(original,Ethernet,YES) && [order isEqual:backup] && !saved.count);
        assert(switchTo(backup,WiFi,NO) && [order isEqual:original]);
        badJournal=YES;
        assert(!switchTo(original,Ethernet,NO) && [order isEqual:original]);
        badJournal=NO; commit=Unchanged;
        assert(!switchTo(original,Ethernet,NO) && [order isEqual:original] && !saved.count);
        commit=Committed;
        assert(!switchTo(original,Ethernet,NO) && [order isEqual:original] && !saved.count);
        badRollback=YES;
        assert(!switchTo(original,Ethernet,NO) && [order isEqual:backup] && [saved isEqual:original]);
        assert(!reconcile(saved) && [saved isEqual:original]);
        badRollback=NO; commit=Applied;
        assert(reconcile(saved) && [order isEqual:original] && !saved.count);
        assert(reconcile(original) && [order isEqual:original]);
        assert(!reconcile(@"broken") && !reconcile(@{@"location":@"other"}));
        order=backup;
        assert(reconcile(original) && [order isEqual:original] && !saved.count);
        puts("PASS: persistent outage, unaffected services, stale or corrupt journal, commit, apply, rollback and restart");
    }
}
