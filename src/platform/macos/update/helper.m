#import "install.h"
#import "eligibility.h"
#include <grp.h>
#include <mach-o/dyld.h>
#include <os/log.h>
#include <pwd.h>

static BOOL number(const char *text, uint64_t max, uint64_t *value) {
    if (!*text) return NO;
    uint64_t n = 0;
    for (const char *p = text; *p; ++p) {
        if (*p < '0' || *p > '9') return NO;
        unsigned d = (unsigned)(*p - '0');
        if (n > (max - d) / 10) return NO;
        n = n * 10 + d;
    }
    *value = n;
    return YES;
}

static int openAsUser(uid_t uid, const char *target) {
    if (uid == 0 || uid == (uid_t)-1) return 1;
    struct passwd pw, *found = NULL;
    char buffer[16384], home[PATH_MAX+5], user[512];
    if (getpwuid_r(uid, &pw, buffer, sizeof buffer, &found) || !found ||
        snprintf(home, sizeof home, "HOME=%s", pw.pw_dir) >= (int)sizeof home ||
        snprintf(user, sizeof user, "USER=%s", pw.pw_name) >= (int)sizeof user ||
        initgroups(pw.pw_name, pw.pw_gid) || setgid(pw.pw_gid) || setuid(uid) ||
        getuid() != uid || geteuid() != uid || setuid(0) == 0 || errno != EPERM || chdir("/")) return 1;
    char *env[] = {home, user, "PATH=/usr/bin:/bin", NULL};
    char *argv[] = {"/usr/bin/open", (char *)target, NULL};
    execve(argv[0], argv, env);
    return 1;
}

static NSString *privateTemp(void) {
    char temp[PATH_MAX], canonical[PATH_MAX];
    size_t needed = confstr(_CS_DARWIN_USER_TEMP_DIR, temp, sizeof temp);
    struct stat st;
    if (!needed || needed > sizeof temp || !realpath(temp, canonical) || lstat(canonical, &st) ||
        !S_ISDIR(st.st_mode) || st.st_uid != geteuid() || (st.st_mode & 077)) return nil;
    return @(canonical);
}

// Lock the namespace only while removing stale work and creating a new
// directory. An active installer holds its own directory open and locked.
static NSString *createWork(NSString *identifier, uid_t uid, int *lock) {
    NSString *root = privateTemp();
    if (!root || !identifier.length) return nil;
    NSCharacterSet *valid = [NSCharacterSet characterSetWithCharactersInString:
        @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_"];
    if ([identifier rangeOfCharacterFromSet:valid.invertedSet].location != NSNotFound) return nil;
    NSString *prefix = [NSString stringWithFormat:@"native-update-%@-%u-work-", identifier, uid];
    int parent = NativeUpdateDirectory(root.fileSystemRepresentation);
    if (parent < 0) return nil;
    if (flock(parent, LOCK_EX)) { close(parent); return nil; }
    NSArray *entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:NULL];
    for (NSString *entry in entries) {
        if (![entry hasPrefix:prefix] || entry.length != prefix.length + 6) continue;
        NSString *path = [root stringByAppendingPathComponent:entry];
        int fd = NativeUpdateDirectory(path.fileSystemRepresentation);
        if (fd < 0) continue;
        struct stat st;
        if (!fstat(fd, &st) && st.st_uid == geteuid() && !flock(fd, LOCK_EX | LOCK_NB))
            removefile(path.fileSystemRepresentation, NULL, REMOVEFILE_RECURSIVE);
        close(fd);
    }
    char name[PATH_MAX];
    NSString *work = nil;
    if ([[root stringByAppendingPathComponent:[prefix stringByAppendingString:@"XXXXXX"]]
            getFileSystemRepresentation:name maxLength:sizeof name] && mkdtemp(name)) {
        *lock = NativeUpdateDirectory(name);
        if (*lock >= 0 && flock(*lock, LOCK_EX | LOCK_NB) == 0) work = @(name);
        else {
            if (*lock >= 0) { close(*lock); *lock = -1; }
            rmdir(name);
        }
    }
    close(parent);
    return work;
}

static BOOL relaunch(NSString *helper, NSString *user, NSString *target) {
    NSTask *session = [NSTask new];
    session.executableURL = [NSURL fileURLWithPath:@"/bin/launchctl"];
    session.arguments = @[@"print", [@"gui/" stringByAppendingString:user]];
    session.standardOutput = NSFileHandle.fileHandleWithNullDevice;
    session.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![session launchAndReturnError:NULL]) return NO;
    [session waitUntilExit];
    if (session.terminationStatus != 0) return NO;
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/bin/launchctl"];
    task.arguments = @[@"asuser", user, helper, @"--relaunch", user, target];
    task.environment = @{@"PATH": @"/usr/bin:/bin"};
    if (![task launchAndReturnError:NULL]) return NO;
    [task waitUntilExit];
    return task.terminationStatus == 0;
}

int main(int argc, char **argv) {
    if (getuid() || geteuid()) return 77;
    uint64_t uid, size;
    if (argc == 4 && !strcmp(argv[1], "--relaunch") && number(argv[2], UINT32_MAX-1, &uid))
        return openAsUser((uid_t)uid, argv[3]);
    if (getppid() != 1 || (argc != 7 && argc != 8) || !number(argv[3], INT64_MAX, &size) || !size ||
        strlen(argv[4]) != 64 || !number(argv[6], UINT32_MAX-1, &uid) || uid == 0) return 77;
    @autoreleasepool {
        char exe[PATH_MAX];
        uint32_t capacity = sizeof exe;
        if (_NSGetExecutablePath(exe, &capacity)) return NativeUpdateBadTarget;
        NSString *target = @(argv[1]), *helper = @(exe);
        if (![helper isEqual:[target stringByAppendingPathComponent:@"Contents/Helpers/native-update"]]) return NativeUpdateBadTarget;
        if (!NativeUpdateLaunchPathTrusted(helper, (uid_t)uid, NativeUpdateAdminOwner) || !NativeUpdateSignedHelper(target, helper))
            return NativeUpdateBadTarget;
        __block int lock = -1;
        __block NSString *work = nil;
        NSString *old = nil;
        NSData *envelope = argc == 8 ? [[NSData alloc] initWithBase64EncodedString:@(argv[7]) options:0] : nil;
        NativeUpdateInstallResult result = NativeUpdateInstall(target, helper, ^NSString *{
            work = createWork(NativeUpdateInfo(target)[@"CFBundleIdentifier"], (uid_t)uid, &lock);
            return work;
        }, @(argv[2]), size, argv[4], @(argv[5]), envelope, (uid_t)uid, 600,
            ^BOOL(const struct stat *st) { return NativeUpdateHasProcesses(st); }, NativeUpdateSameIdentity, &old);
        if (result != NativeUpdateBadTarget && result != NativeUpdateTimedOut) {
            NSString *currentHelper = old ? [old stringByAppendingPathComponent:@"Contents/Helpers/native-update"] : helper;
            if (!relaunch(currentHelper, @(argv[6]), target))
                os_log(OS_LOG_DEFAULT, "Native update: user session unavailable or relaunch failed");
        }
        if (work) removefile(work.fileSystemRepresentation, NULL, REMOVEFILE_RECURSIVE);
        if (lock >= 0) close(lock);
        os_log(OS_LOG_DEFAULT, "Native update: install result %d", result);
        return (int)result;
    }
}
