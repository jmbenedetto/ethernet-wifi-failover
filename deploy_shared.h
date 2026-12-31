// Paths are fixed on both sides of the administrator boundary. The client
// never chooses a privileged destination or supplies the approval digest.
#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <fcntl.h>
#import <sys/acl.h>
#import <sys/stat.h>
#import <unistd.h>

#define JOB "local.ethernet-wifi-failover"
#define HELPERS "/Library/PrivilegedHelperTools"
#define ACTIVE HELPERS "/" JOB
#define INSTALLER ACTIVE ".deploy"
#define CONFIG "/Library/LaunchDaemons/" JOB ".plist"
#define JOURNAL "/private/var/db/" JOB ".pending.plist"

static inline BOOL protectedPath(const char *path, BOOL directory) {
    struct stat st;
    if (lstat(path, &st) || st.st_uid || st.st_gid || (st.st_mode & 0022) ||
        !(directory ? S_ISDIR(st.st_mode) : S_ISREG(st.st_mode))) return NO;
    // A macOS ACL can grant write access even when the mode looks safe.
    acl_t acl = acl_get_file(path, ACL_TYPE_EXTENDED);
    if (!acl) return errno == ENOENT && lstat(path, &st) == 0;
    acl_entry_t entry;
    BOOL empty = acl_get_entry(acl, ACL_FIRST_ENTRY, &entry) != 0 && errno == EINVAL;
    acl_free(acl);
    return empty;
}

static inline BOOL trustedInstaller(void) {
    return protectedPath("/Library", YES) && protectedPath(HELPERS, YES) &&
           protectedPath(INSTALLER, NO) && access(INSTALLER, X_OK) == 0;
}

static inline NSString *sha256(NSData *bytes) {
    if (!bytes.length || bytes.length > UINT32_MAX) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(bytes.bytes, (CC_LONG)bytes.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:64];
    for (unsigned i = 0; i < sizeof digest; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

// Read a bounded snapshot, not a pathname that can change after approval.
static inline NSData *snapshotFile(int fd) {
    struct stat st;
    if (fd < 0 || fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_size <= 0 || st.st_size > 16*1024*1024) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)st.st_size];
    for (size_t pos = 0; pos < data.length;) {
        ssize_t n = pread(fd, (char *)data.mutableBytes + pos, data.length - pos, pos);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return nil;
        pos += n;
    }
    return data;
}
