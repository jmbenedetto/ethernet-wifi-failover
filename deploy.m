// One-time, independently installed administrator tool. Never setuid. No
// arguments, environment overrides, shell, Homebrew execution or network fetch.
#import "deploy_shared.h"
#import "deploy_state.h"
#import <signal.h>

static BOOL validConfig(NSDictionary *cfg, NSString *host) {
    if (![cfg isKindOfClass:NSDictionary.class] || ![cfg[@"Label"] isEqual:@JOB] ||
        cfg[@"Program"] || cfg[@"UserName"] || cfg[@"EnvironmentVariables"] ||
        ![cfg[@"KeepAlive"] isEqual:@YES]) return NO;
    NSArray *args = cfg[@"ProgramArguments"];
    if (![args isKindOfClass:NSArray.class] || args.count != 5 ||
        ![args[0] isEqual:@ACTIVE] || ![args[1] isEqual:@"--active"] ||
        !host.length || ![args[4] isEqual:host] || [args[2] isEqual:args[3]]) return NO;
    for (int i = 2; i <= 3; ++i) {
        if (![args[i] isKindOfClass:NSString.class] ||
            [args[i] rangeOfString:@"\\Aen[0-9]+\\z" options:NSRegularExpressionSearch].location == NSNotFound)
            return NO;
    }
    return YES;
}

static BOOL idleJournal(NSString *path) {
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st)) return errno == ENOENT;
    if (!protectedPath(path.fileSystemRepresentation, NO)) return NO;
    NSDictionary *pending = [NSDictionary dictionaryWithContentsOfFile:path];
    return pending && !pending.count;
}

// Bound failure time. Do not forward launchctl's environment or diagnostics.
static NSString *runChecked(NSString *tool, NSArray *args, int *status) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:tool];
    task.arguments = args;
    task.environment = @{@"PATH":@"/usr/bin:/bin:/usr/sbin:/sbin", @"LC_ALL":@"C"};
    task.standardInput = NSFileHandle.fileHandleWithNullDevice;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    if (![task launchAndReturnError:nil]) return nil;
    dispatch_group_t readers = dispatch_group_create();
    __block NSData *data;
    dispatch_group_async(readers, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        data = [pipe.fileHandleForReading readDataToEndOfFile];
    });
    for (int i = 0; i < 120 && task.running; ++i) usleep(100000);
    if (task.running) { kill(task.processIdentifier, SIGKILL); return nil; }
    if (status && task.terminationReason == NSTaskTerminationReasonExit) *status = task.terminationStatus;
    if (task.terminationStatus || dispatch_group_wait(readers, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)))
        return nil;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static NSString *run(NSString *tool, NSArray *args) {
    return runChecked(tool, args, NULL);
}

static BOOL signature(NSString *path) {
    return run(@"/usr/bin/codesign", @[@"--verify", @"--strict", @"--all-architectures", path]) != nil;
}

static BOOL matches(NSString *path, NSData *bytes) {
    return [bytes isEqual:[NSData dataWithContentsOfFile:path]];
}

// Use an atomic rename on the same filesystem. The backup stays linked even
// after a successful rollback. Tests exercise this exact transaction on disk.
static int replaceHelper(NSString *live, NSString *dir, NSData *original, NSData *candidate,
                         NSString *approved, BOOL (^preflight)(void), BOOL (^restart)(BOOL restoring)) {
    if (!approved.length || ![sha256(candidate) isEqual:approved] || !matches(live, original)) return 77;
    if ([candidate isEqual:original]) return 0;
    NSString *stage = [dir stringByAppendingPathComponent:@"candidate"];
    NSString *backup = [dir stringByAppendingPathComponent:@"previous"];
    NSString *restore = [dir stringByAppendingPathComponent:@"restore"];
    if (![candidate writeToFile:stage options:NSDataWritingWithoutOverwriting error:nil] ||
        chmod(stage.fileSystemRepresentation, 0755) ||
        (geteuid() == 0 && !protectedPath(stage.fileSystemRepresentation, NO)) ||
        !matches(stage, candidate) || !signature(stage) ||
        !preflight() || !matches(live, original) ||
        link(live.fileSystemRepresentation, backup.fileSystemRepresentation) || !matches(backup, original) ||
        link(backup.fileSystemRepresentation, restore.fileSystemRepresentation)) {
        fprintf(stderr, "Staging, signature or preflight failed. No replacement.\n");
        return 74;
    }
    fprintf(stderr, "Rollback copy: %s\n", backup.fileSystemRepresentation);
    if (rename(stage.fileSystemRepresentation, live.fileSystemRepresentation)) return 74;
    if (matches(live, candidate) && restart(NO)) {
        unlink(restore.fileSystemRepresentation);
        puts("Deployment verified. Previous helper retained.");
        return 0;
    }
    fprintf(stderr, "Activation failed. Restoring previous helper.\n");
    if (!matches(restore, original) || rename(restore.fileSystemRepresentation, live.fileSystemRepresentation) ||
        !matches(live, original) || !restart(YES)) {
        fprintf(stderr, "ALERT: rollback not verified. Check the system job locally.\n");
        return 70;
    }
    fprintf(stderr, "Previous helper restored and restarted.\n");
    return 75;
}

// Fail closed on an unrecognized launchctl format. Ignore all environment
// entries, and check the arguments loaded by launchd, not just the plist.
static pid_t jobPID(NSString *info, NSArray *expected) {
    BOOL running = NO, program = NO, args = NO, inArgs = NO;
    NSMutableArray *actual = [NSMutableArray array];
    pid_t pid = 0;
    for (NSString *line in [info componentsSeparatedByString:@"\n"]) {
        NSString *field = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (inArgs) {
            if ([field isEqual:@"}"]) { inArgs = NO; args = [actual isEqual:expected]; }
            else [actual addObject:field];
        } else if (![line hasPrefix:@"\t"] || [line hasPrefix:@"\t\t"]) continue;
        else if ([field isEqual:@"arguments = {"]) inArgs = YES;
        else if ([field isEqual:@"state = running"]) running = YES;
        else if ([field isEqual:@"program = " ACTIVE]) program = YES;
        else if ([field hasPrefix:@"pid = "]) pid = [field substringFromIndex:6].intValue;
    }
    return running && program && args && !inArgs && pid > 1 ? pid : 0;
}

#ifndef DEPLOY_TEST
static pid_t runningPID(NSDictionary *cfg) {
    NSString *info = run(@"/bin/launchctl", @[@"print", @"system/" JOB]);
    pid_t pid = jobPID(info, cfg[@"ProgramArguments"]);
    char exe[PROC_PIDPATHINFO_MAXSIZE];
    if (!pid || proc_pidpath(pid, exe, sizeof exe) <= 0 || strcmp(exe, ACTIVE) ||
        !identityFor(pid, @ACTIVE, 0)) return 0;
    return pid;
}

static BOOL healthy(NSDictionary *cfg, pid_t pid) {
    if (!pid || !idleJournal(@JOURNAL) || !protectedPath(ACTIVE, NO) ||
        ![cfg isEqual:[NSDictionary dictionaryWithContentsOfFile:@CONFIG]]) return NO;
    NSArray *args = cfg[@"ProgramArguments"];
    NSString *probe = run(@ACTIVE, @[@"--once", args[2], args[3]]);
    return [probe containsString:@" internet=up "] && [probe containsString:@"decision=keep current order"] &&
           idleJournal(@JOURNAL) && runningPID(cfg) == pid;
}

static BOOL activate(NSDictionary *cfg, BOOL requireReady) {
    pid_t before = runningPID(cfg);
    if (!run(@"/bin/launchctl", @[@"kickstart", @"-k", @"system/" JOB])) return NO;
    for (int i = 0; i < 24; ++i) {
        usleep(500000);
        pid_t pid = runningPID(cfg);
        if (!pid || pid == before || (requireReady && !readyFor(pid))) continue;
        return healthy(cfg, pid) && (!requireReady || readyFor(pid));
    }
    return NO;
}

// Older jobs don't participate in the change lock. Pause only that exact
// launchd job, then recheck its journal before replacing anything.
static BOOL pauseLegacy(pid_t pid) {
    if (!run(@"/bin/launchctl", @[@"kill", @"SIGSTOP", @"system/" JOB])) return NO;
    struct proc_bsdinfo info = {0};
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof info) == sizeof info &&
           info.pbi_status == SSTOP && info.pbi_uid == 0 && idleJournal(@JOURNAL);
}

static NSString *approval(void) {
    FILE *tty = fopen("/dev/tty", "r+");
    if (!tty) return nil;
    fprintf(tty, "Enter independently verified switcher SHA-256 (blank cancels): ");
    fflush(tty);
    char line[67];
    BOOL valid = fgets(line, sizeof line, tty) && strlen(line) == 65 && line[64] == '\n';
    fclose(tty);
    if (!valid) return nil;
    line[64] = 0;
    return @(line).lowercaseString;
}

static int deploy(void) {
    char exe[PROC_PIDPATHINFO_MAXSIZE], host[256] = {0};
    if (geteuid() != 0 || proc_pidpath(getpid(), exe, sizeof exe) <= 0 || strcmp(exe, INSTALLER) ||
        !trustedInstaller() || !protectedPath(ACTIVE, NO) || !protectedPath("/Library/LaunchDaemons", YES) ||
        !protectedPath(CONFIG, NO) || gethostname(host, sizeof host) || chdir(HELPERS)) {
        fprintf(stderr, "Refusing deployment: check root-owned updater, service and permissions.\n");
        return 77;
    }
    umask(0077);
    int lock = open(INSTALLER ".lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (lock < 0 || flock(lock, LOCK_EX | LOCK_NB)) {
        fprintf(stderr, "Updater busy or unable to lock.\n");
        return 75;
    }
    NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:@CONFIG];
    NSData *candidate = snapshotFile(STDIN_FILENO);
    NSData *original = [NSData dataWithContentsOfFile:@ACTIVE];
    if (!validConfig(cfg, @(host))) {
        fprintf(stderr, "Expected active configuration for this host.\n");
        return 78;
    }
    pid_t pid = runningPID(cfg);
    if (!candidate || !original || !pid || !idleJournal(@JOURNAL) || !signature(@ACTIVE)) {
        fprintf(stderr, "Invalid input, service configuration, running job, signature or pending transaction.\n");
        return 78;
    }
    if ([original isEqual:candidate]) return readyFor(pid) && healthy(cfg, pid) ? 0 : 78;
    NSString *approved = approval();
    if (![approved isEqual:sha256(candidate)]) {
        fprintf(stderr, "Deployment cancelled or checksum mismatch.\n");
        return 77;
    }
    if (mkdir(".backup", 0700) && errno != EEXIST) return 74;
    char dir[] = HELPERS "/.backup/upgrade.XXXXXX";
    if (!protectedPath(".backup", YES) || !mkdtemp(dir)) return 74;
    // The updater and cooperating daemons serialize all network changes.
    // Even a healthy probe must not allow a replacement during a cable trial.
    signal(SIGHUP, SIG_IGN); signal(SIGINT, SIG_IGN); signal(SIGTERM, SIG_IGN); signal(SIGPIPE, SIG_IGN);
    int guard = changeLock();
    if (guard < 0) {
        fprintf(stderr, "Network change in progress or lock unavailable. Try later.\n");
        return 75;
    }
    // A successful rollback to a pre-readiness version can leave the failed
    // candidate's stale record. Only a job without the protocol may use the
    // legacy pause path; an unhealthy new job must not bypass readiness.
    int status = -1;
    NSString *protocol = runChecked(@ACTIVE, @[@"--deployment-protocol"], &status);
    BOOL legacy = status == 64; // original switcher's usage error for unknown options
    if (!legacy && ![protocol isEqual:@"ready-v1\n"]) {
        fprintf(stderr, "Unsupported daemon deployment protocol.\n");
        return 78;
    }
    __block BOOL paused = NO;
    int result;
    @try {
        result = replaceHelper(@ACTIVE, @(dir), original, candidate, approved, ^BOOL{
            if (!healthy(cfg, pid)) return NO;
            if (!legacy) return readyFor(pid);
            paused = YES;
            return pauseLegacy(pid);
        }, ^BOOL(BOOL restoring){
            return activate(cfg, !restoring || !legacy);
        });
    } @finally {
        if (paused) run(@"/bin/launchctl", @[@"kill", @"SIGCONT", @"system/" JOB]);
        close(guard);
    }
    return result;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 1 || !argv[0]) return 64;
        return deploy();
    }
}
#endif
