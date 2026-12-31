// Exercise real files, SHA-256 and macOS signature validation. No launchd,
// privilege elevation, network calls or writes outside the test directory.
#define DEPLOY_TEST 1
#import "deploy.m"
#import <assert.h>

static void configurationTests(void) {
    NSString *host = @"example.invalid";
    NSMutableDictionary *cfg = [@{@"Label":@JOB, @"KeepAlive":@YES,
        @"ProgramArguments":@[@ACTIVE, @"--active", @"en1", @"en2", host]} mutableCopy];
    assert(validConfig(cfg, host));
    NSString *job = @"system/" JOB " = {\n\tstate = running\n\tprogram = " ACTIVE "\n"
        "\targuments = {\n\t\t" ACTIVE "\n\t\t--active\n\t\ten1\n\t\ten2\n\t\texample.invalid\n\t}\n\tpid = 123\n}";
    assert(jobPID(job, cfg[@"ProgramArguments"]) == 123);
    assert(!jobPID(job, @[]));
    assert(!jobPID([job stringByReplacingOccurrencesOfString:@"running" withString:@"waiting"], cfg[@"ProgramArguments"]));
    assert(!jobPID(nil, cfg[@"ProgramArguments"]));
    assert(!validConfig(cfg, @"other.invalid"));
    cfg[@"Program"] = @"/usr/bin/false";
    assert(!validConfig(cfg, host));
    [cfg removeObjectForKey:@"Program"];
    for (id bad in @[@[], @42, @[@ACTIVE, @"--active", @"en1", @"en1", host],
                      @[@ACTIVE, @"--active", @"en1", @"utun0", host],
                      @[@ACTIVE, @"--active", @"en1", @"en2\n", host],
                      @[@"/usr/local/bin/switch", @"--active", @"en1", @"en2", host]]) {
        cfg[@"ProgramArguments"] = bad;
        assert(!validConfig(cfg, host));
    }
}

static void transactionTests(NSString *root, NSData *original, NSData *candidate) {
    assert(original && candidate && ![original isEqual:candidate]);
    NSString *live = [root stringByAppendingPathComponent:@"live"];
    NSString *backup = [root stringByAppendingPathComponent:@"previous"];
    assert([original writeToFile:live atomically:NO]);
    assert(!protectedPath(live.fileSystemRepresentation, NO));
    NSDictionary *identity = identityFor(getpid(), live, getuid());
    assert(identity && !identityFor(getpid(), live, 0));
    assert([identity isEqual:identityFor(getpid(), live, getuid())]);
    assert(idleJournal(backup));
    const char *lockName = [root stringByAppendingPathComponent:@"lock"].fileSystemRepresentation;
    int lock = lockChangesAt(lockName);
    assert(lock >= 0 && lockChangesAt(lockName) < 0);
    close(lock);
    lock = lockChangesAt(lockName);
    assert(lock >= 0);
    close(lock);
    assert(!idleJournal(live));
    __block int starts = 0;
    BOOL (^ok)(void) = ^BOOL{ return YES; };
    BOOL (^no)(void) = ^BOOL{ return NO; };
    BOOL (^unexpected)(BOOL) = ^BOOL(BOOL restoring){ (void)restoring; ++starts; return NO; };
    assert(replaceHelper(live, root, original, original, sha256(original), no, unexpected) == 0);
    assert(replaceHelper(live, root, original, candidate, @"", no, unexpected) == 77);
    assert(replaceHelper(live, root, original, candidate, sha256(original), no, unexpected) == 77);
    assert(replaceHelper(live, root, candidate, original, sha256(original), no, unexpected) == 77);
    assert(!starts && matches(live, original));
    for (NSString *reason in @[@"bad-signature", @"unhealthy", @"occupied", @"rollback", @"double-failure", @"success"]) {
        NSString *dir = [root stringByAppendingPathComponent:reason];
        assert(mkdir(dir.fileSystemRepresentation, 0700) == 0);
        NSString *saved = [dir stringByAppendingPathComponent:@"previous"];
        BOOL success = [reason isEqual:@"success"];
        BOOL rollback = [reason isEqual:@"rollback"];
        BOOL bothFail = [reason isEqual:@"double-failure"];
        NSData *bytes = [reason isEqual:@"bad-signature"] ? [@"invalid" dataUsingEncoding:NSUTF8StringEncoding] : candidate;
        if ([reason isEqual:@"occupied"]) assert([bytes writeToFile:saved atomically:NO]);
        starts = 0;
        int result = replaceHelper(live, dir, original, bytes, sha256(bytes),
            [reason isEqual:@"unhealthy"] ? no : ok, ^BOOL(BOOL restoring){
                ++starts;
                assert(restoring == (starts == 2));
                assert(matches(live, starts == 1 ? candidate : original));
                assert(matches(saved, original));
                return success || (rollback && starts == 2);
            });
        assert(result == (success ? 0 : rollback ? 75 : bothFail ? 70 : 74));
        assert(starts == (success ? 1 : (rollback || bothFail) ? 2 : 0));
        assert(matches(live, success ? candidate : original));
        assert([identity isEqual:identityFor(getpid(), live, getuid())] == !success);
        if (starts) assert(matches(saved, original));
        if ([reason isEqual:@"occupied"]) assert(matches(saved, candidate));
    }
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        assert(argc == 2 && getuid() != 0);
        (void)trustedInstaller;
        assert(protectedPath("/Library", YES));
        assert(!protectedPath("/Library", NO));
        assert([sha256([@"abc" dataUsingEncoding:NSUTF8StringEncoding])
            isEqual:@"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"]);
        configurationTests();
        NSString *out = @(argv[1]);
        NSString *monitor = [out stringByAppendingPathComponent:@"monitor"];
        NSString *candidate = [out stringByAppendingPathComponent:@"switch"];
        int fd = open(candidate.fileSystemRepresentation, O_RDONLY);
        NSData *bytes = snapshotFile(fd);
        assert(bytes && matches(candidate, bytes));
        close(fd);
        assert(!snapshotFile(-1));
        char pattern[PATH_MAX];
        assert(snprintf(pattern, sizeof pattern, "%s/deploy-test.XXXXXX", argv[1]) < (int)sizeof pattern);
        assert(mkdtemp(pattern));
        NSString *root = @(pattern);
        transactionTests(root, [NSData dataWithContentsOfFile:monitor], bytes);
        assert([NSFileManager.defaultManager removeItemAtPath:root error:nil]);
        puts("PASS: launchd arguments, process identity, lock exclusion, pinned digest, signature, no-op, staging, backup, activation, rollback and rollback failure");
    }
    return 0;
}
