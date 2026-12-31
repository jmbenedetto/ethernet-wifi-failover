// The daemon holds this lock around preference writes. The updater holds it
// from the last preflight through restart and rollback, never during approval.
#import "deploy_shared.h"
#import <libproc.h>
#import <sys/file.h>
#import <sys/proc.h>
#define READY "/private/var/db/" JOB ".ready.plist"
#define CHANGE_LOCK "/private/var/db/" JOB ".change.lock"

static inline int lockChangesAt(const char *path) {
    int fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) return -1;
    if (flock(fd, LOCK_EX | LOCK_NB) == 0) return fd;
    close(fd);
    return -1;
}

static inline int changeLock(void) {
    return lockChangesAt(CHANGE_LOCK);
}

// A PID can be reused. Bind readiness to a root process's start time and to
// the inode seen at startup, so an interrupted rename isn't a successful deploy.
static inline NSDictionary *identityFor(pid_t pid, NSString *path, uid_t owner) {
    struct proc_bsdinfo info = {0};
    struct stat st;
    if (pid <= 1 || proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof info) != sizeof info ||
        info.pbi_uid != owner || info.pbi_status == SSTOP || info.pbi_status == SZOMB ||
        lstat(path.fileSystemRepresentation, &st) || !S_ISREG(st.st_mode)) return nil;
    return @{@"pid":@(pid), @"sec":@(info.pbi_start_tvsec), @"usec":@(info.pbi_start_tvusec),
             @"device":@(st.st_dev), @"inode":@(st.st_ino)};
}

static inline BOOL readyFor(pid_t pid) {
    if (!protectedPath(READY, NO)) return NO;
    NSDictionary *record = [NSDictionary dictionaryWithContentsOfFile:@READY];
    return [record isEqual:identityFor(pid, @ACTIVE, 0)];
}
