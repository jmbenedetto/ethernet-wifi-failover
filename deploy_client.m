#import "deploy_shared.h"
#import "deploy_state.h"
#import <mach-o/dyld.h>
#import <stdlib.h>

// Resolve the actual keg even if the user invoked Homebrew's bin symlink.
static NSString *candidatePath(void) {
    char exe[PATH_MAX], real[PATH_MAX];
    uint32_t size = sizeof exe;
    if (_NSGetExecutablePath(exe, &size) || !realpath(exe, real)) return nil;
    NSString *dir = @(real).stringByDeletingLastPathComponent;
    if ([dir.lastPathComponent isEqual:@"bin"])
        dir = [dir.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"libexec"];
    return [dir stringByAppendingPathComponent:@"switch"];
}

int deployClient(BOOL checkOnly) {
    if (geteuid() == 0) {
        fprintf(stderr, "Run deploy as your normal user, not with sudo.\n");
        return 77;
    }
    NSString *path = candidatePath();
    int fd = path ? open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) : -1;
    NSData *candidate = snapshotFile(fd);
    if (fd < 0 || !candidate) {
        fprintf(stderr, "Cannot read the packaged switcher. Check the Homebrew installation.\n");
        return 66;
    }
    NSData *active = protectedPath(ACTIVE, NO) ? [NSData dataWithContentsOfFile:@ACTIVE] : nil;
    printf("Packaged SHA-256: %s\n", sha256(candidate).UTF8String);
    if (active) printf("Installed SHA-256: %s\n", sha256(active).UTF8String);
    BOOL same = [candidate isEqual:active];
    BOOL ready = trustedInstaller();
    if (!ready) fprintf(stderr, "Trusted updater missing or unsafe. See README: one-time setup.\n");
    if (same) {
        NSDictionary *record = [NSDictionary dictionaryWithContentsOfFile:@READY];
        if (!readyFor([record[@"pid"] intValue])) {
            fprintf(stderr, "Files match but daemon readiness is unconfirmed. Check the job locally.\n");
            return 78;
        }
        puts("Package and active daemon match. No restart needed.");
        return 0;
    }
    if (!active) {
        fprintf(stderr, "No protected active helper. This command only upgrades existing installations.\n");
        return 78;
    }
    if (checkOnly) {
        puts("Different build. No changes made.");
        return 1;
    }
    if (!ready) return 78;
    if (!isatty(STDIN_FILENO) || !isatty(STDERR_FILENO)) {
        fprintf(stderr, "Deployment requires an administrator at a terminal.\n");
        return 77;
    }
    puts("Verify the new SHA-256 independently. The trusted updater will ask for it.");
    fflush(stdout);
    // sudo authenticates on the controlling terminal. Its stdin is the open
    // candidate, not a script, a password, a filename, or a shell command.
    if (dup2(fd, STDIN_FILENO) < 0) return 74;
    close(fd);
    execl("/usr/bin/sudo", "sudo", "-k", "--", INSTALLER, (char *)NULL);
    perror("sudo");
    return 77;
}
