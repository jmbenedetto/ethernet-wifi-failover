// Ethernet Wi-Fi Failover. The normal build contains no network preference writer.
#import <Foundation/Foundation.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <os/log.h>
#import <time.h>
#import <unistd.h>
#import "policy.h"

static NSString *devices[Paths];
static NSString *const names[] = {@"Ethernet", @"Wi-Fi"};

static double now(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9; }
static void report(NSString *line) {
    os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_DEFAULT, "EthernetWiFiFailover: %{public}s", line.UTF8String);
    puts(line.UTF8String);
    fflush(stdout);
}

// Use normal system routing, DNS, TLS and proxy settings. No adapter binding,
// tunnel exceptions, cached responses, cookies, credentials or redirects.
@interface NoRedirect : NSObject <NSURLSessionTaskDelegate>
@end
@implementation NoRedirect
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
 willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest *))completionHandler {
    completionHandler(nil);
}
@end

static int reachability(NSData *data, NSHTTPURLResponse *response, NSError *error, int index) {
    if (error) {
        if (![error.domain isEqual:NSURLErrorDomain]) return Unknown;
        switch (error.code) {
            case NSURLErrorTimedOut: case NSURLErrorCannotFindHost:
            case NSURLErrorCannotConnectToHost: case NSURLErrorNetworkConnectionLost:
            case NSURLErrorDNSLookupFailed: case NSURLErrorNotConnectedToInternet:
                return Down;
            default: return Unknown; // e.g. local policy or trust errors
        }
    }
    if (index==1) return response.statusCode==204 ? Up : Unknown;
    if (response.statusCode!=200) return Unknown;
    NSString *html=[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    return [html containsString:@"<BODY>Success</BODY>"] ||
           [html.lowercaseString containsString:@"<body>success</body>"] ? Up : Unknown;
}

static NSURLSession *session;
static int check(void) {
    if (!session) {
        NSURLSessionConfiguration *c=[NSURLSessionConfiguration ephemeralSessionConfiguration];
        c.URLCache=nil;
        c.HTTPCookieStorage=nil;
        c.URLCredentialStorage=nil;
        c.requestCachePolicy=NSURLRequestReloadIgnoringLocalCacheData;
        c.timeoutIntervalForRequest=3;
        c.timeoutIntervalForResource=4;
        c.waitsForConnectivity=NO;
        session=[NSURLSession sessionWithConfiguration:c delegate:[NoRedirect new] delegateQueue:nil];
    }
    NSArray *urls=@[@"https://www.apple.com/library/test/success.html",
                    @"https://www.gstatic.com/generate_204"];
    dispatch_group_t group=dispatch_group_create();
    // NSURLSession uses a serial delegate queue for these two completion blocks.
    __block int good=0, failed=0;
    for (int i=0;i<2;i++) {
        dispatch_group_enter(group);
        [[session dataTaskWithURL:[NSURL URLWithString:urls[i]]
                completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            int result=reachability(data,(NSHTTPURLResponse *)response,error,i);
            good+=result==Up;
            failed+=result==Down;
            dispatch_group_leave(group);
        }] resume];
    }
    if (dispatch_group_wait(group,dispatch_time(DISPATCH_TIME_NOW, 5*NSEC_PER_SEC))) return Unknown;
    return good ? Up : failed==2 ? Down : Unknown;
}

static NSString *status(int h) { return h==Up ? @"up" : h==Down ? @"down" : @"unknown"; }

// The stored order can include services omitted by networksetup.
static int listDevices(void) {
    SCPreferencesRef prefs=SCPreferencesCreate(NULL,CFSTR("EthernetWiFiFailover"),NULL);
    if (!prefs) return 1;
    SCNetworkSetRef set=SCNetworkSetCopyCurrent(prefs);
    CFRelease(prefs);
    if (!set) return 1;
    NSArray *order=[(__bridge NSArray *)SCNetworkSetGetServiceOrder(set) copy];
    NSArray *services=CFBridgingRelease(SCNetworkSetCopyServices(set));
    puts("Order  Device  Type  Status  Service");
    for (NSUInteger n=0;n<order.count;n++) {
        for (id obj in services) {
            SCNetworkServiceRef svc=(__bridge SCNetworkServiceRef)obj;
            if (![order[n] isEqual:(__bridge NSString *)SCNetworkServiceGetServiceID(svc)]) continue;
            SCNetworkInterfaceRef iface=SCNetworkServiceGetInterface(svc);
            NSString *dev=iface ? (__bridge NSString *)SCNetworkInterfaceGetBSDName(iface) : nil;
            NSString *type=iface ? (__bridge NSString *)SCNetworkInterfaceGetInterfaceType(iface) : nil;
            NSString *name=(__bridge NSString *)SCNetworkServiceGetName(svc);
            printf("%lu  %s  %s  %s  %s\n",(unsigned long)n+1,(dev ?: @"-").UTF8String,
                   (type ?: @"-").UTF8String,SCNetworkServiceGetEnabled(svc) ? "enabled" : "disabled",
                   (name ?: @"-").UTF8String);
            break;
        }
    }
    CFRelease(set);
    return order.count && services.count ? 0 : 1;
}

// Keep all unrelated service IDs and their positions intact. Require the two
// enabled interfaces with matching device types and refuse unmanaged first slots.
static NSDictionary *snapshot(SCNetworkSetRef set) {
    if (!set) return nil;
    NSArray *order = [(__bridge NSArray *)SCNetworkSetGetServiceOrder(set) copy];
    NSArray *services = CFBridgingRelease(SCNetworkSetCopyServices(set));
    NSMutableArray *ids = [@[@"", @""] mutableCopy];
    for (id obj in services) {
        SCNetworkServiceRef svc = (__bridge SCNetworkServiceRef)obj;
        SCNetworkInterfaceRef iface = SCNetworkServiceGetInterface(svc);
        if (!iface || !SCNetworkServiceGetEnabled(svc)) continue;
        NSString *device = (__bridge NSString *)SCNetworkInterfaceGetBSDName(iface);
        CFStringRef type = SCNetworkInterfaceGetInterfaceType(iface);
        if (!type) continue;
        for (int i=0; i<Paths; i++) {
            CFStringRef required=i==Ethernet ? kSCNetworkInterfaceTypeEthernet : kSCNetworkInterfaceTypeIEEE80211;
            if (![device isEqual:devices[i]] || !CFEqual(type,required)) continue;
            if ([ids[i] length]) return nil;
            ids[i] = (__bridge NSString *)SCNetworkServiceGetServiceID(svc);
        }
    }
    if (![order containsObject:ids[0]] || ![order containsObject:ids[1]] ||
        ![ids containsObject:order.firstObject]) return nil;
    return @{@"order":order, @"ids":ids, @"location":(__bridge NSString *)SCNetworkSetGetSetID(set)};
}

static NSDictionary *readOrder(void) {
    SCPreferencesRef prefs = SCPreferencesCreate(NULL,CFSTR("EthernetWiFiFailover"),NULL);
    if (!prefs) return nil;
    SCNetworkSetRef set = SCNetworkSetCopyCurrent(prefs);
    NSDictionary *value = snapshot(set);
    if (set) CFRelease(set);
    CFRelease(prefs);
    return value;
}

static int firstPath(NSDictionary *config) {
    if (!config) return Hold;
    return [config[@"ids"][Ethernet] isEqual:[config[@"order"] firstObject]] ? Ethernet : WiFi;
}

static NSDictionary *networkState(NSString *key) {
    id value=CFBridgingRelease(SCDynamicStoreCopyValue(NULL,(__bridge CFStringRef)key));
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

// A local link and a usable IPv4 address allow a trial, not a claim that
// the wired ISP works. HTTPS still follows the operating system and VPN.
static BOOL cableReady(void) {
    NSString *base=[@"State:/Network/Interface/" stringByAppendingString:devices[Ethernet]];
    if (![networkState([base stringByAppendingString:@"/Link"])[@"Active"] boolValue]) return NO;
    for (NSString *addr in networkState([base stringByAppendingString:@"/IPv4"])[@"Addresses"]) {
        if (![addr hasPrefix:@"169.254."] && ![addr isEqual:@"0.0.0.0"]) return YES;
    }
    return NO;
}

#ifdef ENABLE_SWITCH
#import "deploy_shared.h"
#import "deploy_state.h"

static BOOL verifyCable(void) {
    int successes=0;
    for (int i=0;i<3;i++) {
        sleep(i==0 ? 2 : 4);
        if (!cableReady()) return NO;
        [session invalidateAndCancel];
        session=nil;
        if (check()==Up && [networkState(@"State:/Network/Global/IPv4")[@"PrimaryInterface"]
                            isEqual:devices[Ethernet]]) {
            if (++successes==2) return YES;
        } else successes=0;
        if (i==1 && !successes) return NO;
    }
    return NO;
}

typedef enum { Unchanged, Committed, Applied } Outcome;
static Outcome replaceOrder(NSDictionary *before, NSDictionary *after) {
    SCPreferencesRef prefs = SCPreferencesCreate(NULL,CFSTR("EthernetWiFiFailover"),NULL);
    if (!prefs) return Unchanged;
    Outcome outcome=Unchanged;
    if (SCPreferencesLock(prefs,FALSE)) {
        SCPreferencesSynchronize(prefs);
        SCNetworkSetRef set = SCNetworkSetCopyCurrent(prefs);
        if ([before isEqual:snapshot(set)] &&
            SCNetworkSetSetServiceOrder(set,(__bridge CFArrayRef)after[@"order"]) &&
            SCPreferencesCommitChanges(prefs)) {
            outcome = SCPreferencesApplyChanges(prefs) ? Applied : Committed;
        }
        if (set) CFRelease(set);
        SCPreferencesUnlock(prefs);
    }
    CFRelease(prefs);
    return outcome;
}

// Only used by the root daemon. Leave an explicit empty record after a
// completed transaction. Corruption or an unexpected order blocks all writes.
static NSString *const journal=@"/var/db/local.ethernet-wifi-failover.pending.plist";

static BOOL record(NSDictionary *value) {
    NSError *error=nil;
    NSData *data=[NSPropertyListSerialization dataWithPropertyList:value
                  format:NSPropertyListBinaryFormat_v1_0 options:0 error:&error];
    return data && [data writeToFile:journal options:NSDataWritingAtomic error:&error];
}

#include "transaction.h"

static BOOL recover(void) {
    NSError *error=nil;
    NSData *data=[NSData dataWithContentsOfFile:journal options:0 error:&error];
    if (!data) return [error.domain isEqual:NSCocoaErrorDomain] && error.code==NSFileReadNoSuchFileError;
    id pending=[NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:&error];
    if ([pending isKindOfClass:NSDictionary.class] && ![pending count]) return YES;
    int lock=changeLock();
    if (lock<0) return NO;
    BOOL restored=reconcile(pending);
    close(lock);
    return restored;
}
#endif

static BOOL deviceName(const char *value) {
    return strncmp(value,"en",2)==0 && value[2] && strspn(value+2,"0123456789")==strlen(value+2);
}

#ifndef ENABLE_SWITCH
int deployClient(BOOL checkOnly);
#endif

static int usage(void) {
    fprintf(stderr,"Usage: %s --list\n       %s --once|--monitor ETHERNET_DEVICE WIFI_DEVICE\n",getprogname(),getprogname());
#ifdef ENABLE_SWITCH
    fprintf(stderr,"       %s --active ETHERNET_DEVICE WIFI_DEVICE EXPECTED_HOSTNAME\n",getprogname());
#else
    fprintf(stderr,"       %s deploy [--check]\n",getprogname());
#endif
    return 64;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc==2 && strcmp(argv[1],"--list")==0) return listDevices();
#ifdef ENABLE_SWITCH
        if (argc==2 && !strcmp(argv[1],"--deployment-protocol")) {
            puts("ready-v1");
            return 0;
        }
#else
        if (argc>=2 && !strcmp(argv[1],"deploy")) {
            if (argc==2) return deployClient(NO);
            if (argc==3 && !strcmp(argv[2],"--check")) return deployClient(YES);
            return usage();
        }
#endif
        BOOL active=NO, once=argc==4 && strcmp(argv[1],"--once")==0;
#ifdef ENABLE_SWITCH
        active=argc==5 && strcmp(argv[1],"--active")==0;
        if (active) {
            char host[256]={0};
            if (geteuid()!=0 || gethostname(host,sizeof(host))!=0 || strcmp(host,argv[4])!=0) {
                fprintf(stderr,"Active mode requires root and the configured host.\n");
                return 77;
            }
        }
#endif
        if (!once && !active && !(argc==4 && strcmp(argv[1],"--monitor")==0)) return usage();
        if (!deviceName(argv[2]) || !deviceName(argv[3]) || !strcmp(argv[2],argv[3])) return usage();
        devices[Ethernet]=@(argv[2]);
        devices[WiFi]=@(argv[3]);
        report(active ? @"active; prefer Ethernet, Wi-Fi backup" : @"monitor only; no network changes");
        BOOL locked=NO;
#ifdef ENABLE_SWITCH
        NSDictionary *identity=active ? identityFor(getpid(),@ACTIVE,0) : nil;
        BOOL announced=NO;
        if (active && !recover()) {
            locked=YES;
            report(@"ALERT: pending change unresolved; monitoring until inspected and restarted");
        }
#endif
        Policy p={0};
        NSString *previous=nil;
        NSDictionary *priorConfig=nil;
        double heartbeat=0;
        for (;;) {
            @autoreleasepool {
                double start=now();
                NSDictionary *config=readOrder();
                if (![priorConfig isEqual:config]) {
                    breakStreak(&p);
                    [session invalidateAndCancel];
                    session=nil;
                }
                priorConfig=config;
                int first=firstPath(config);
                int internet=check();
                BOOL valid=first!=Hold && [config isEqual:readOrder()] && !locked;
                BOOL ready=cableReady();
                int target=decide(&p,now(),valid ? first : Hold,internet,ready);
#ifdef ENABLE_SWITCH
                // Signal only after recovery and a real successful probe. Never
                // refresh the startup inode from a replacement at the same path.
                BOOL readyNow=active && identity && valid && internet==Up && target==Hold;
                if (active && readyNow!=announced) {
                    NSDictionary *record=readyNow ? identity : @{};
                    if ([record writeToFile:@READY atomically:YES]) announced=readyNow;
                    else report(@"ALERT: cannot update daemon readiness");
                }
#endif
                NSString *decision=@"keep current order";
                if (locked) decision=@"hold: unresolved transaction";
                else if (!valid) decision=@"hold: service order unknown or changed";
                else if (internet==Unknown) decision=@"hold: inconclusive check";
                else if (target!=Hold) {
                    BOOL trial=internet==Up && target==Ethernet;
                    NSString *action=trial ? @"would test Ethernet; Wi-Fi rollback armed in active mode" : @"would swap";
#ifdef ENABLE_SWITCH
                    if (active) {
                        int lock=changeLock();
                        if (lock<0) {
                            report(@"hold: network change lock unavailable");
                            [NSThread sleepForTimeInterval:Interval];
                            continue;
                        }
                        BOOL verified=switchTo(config,target,trial);
                        close(lock);
                        [session invalidateAndCancel];
                        session=nil;
                        if (!verified) {
                            NSDictionary *pending=[NSDictionary dictionaryWithContentsOfFile:journal];
                            locked=!pending || pending.count!=0;
                        }
                        action=locked ? @"ALERT: inspect journal" :
                               verified ? @"order swap verified" : @"order swap not confirmed";
                    }
#endif
                    if (trial) triedCable(&p,now());
                    else attempted(&p,now());
                    decision=[NSString stringWithFormat:@"%@; %@ retry floor %ds",action,
                              trial ? @"cable trial" : @"outage",trial ? CableWait : p.delay];
                } else if (internet==Down) {
                    decision=p.failures<Threshold ? @"confirming failure" : @"waiting for retry";
                }
                NSString *line=[NSString stringWithFormat:@"first=%@ internet=%@ wiredLink=%@ decision=%@",
                    first==Hold ? @"unknown" : names[first],status(internet),ready ? @"ready" : @"not ready",decision];
                if (![line isEqual:previous] || start>=heartbeat) {
                    report(line); previous=line; heartbeat=start+300;
                }
                if (once) break;
                [NSThread sleepForTimeInterval:MAX(0.0,Interval-(now()-start))];
            }
        }
    }
    return 0;
}
