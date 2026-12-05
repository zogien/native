#pragma once
#import "archive.h"
#import "policy.h"
#include <fts.h>
#include <libproc.h>
#include <removefile.h>
#include <sys/file.h>
#include <sys/acl.h>
#include <sys/stat.h>
#include <sys/xattr.h>

typedef enum {
    NativeUpdateInstalled, NativeUpdateBadTarget, NativeUpdateWorkFailed, NativeUpdateInvalidArchive,
    NativeUpdateInvalidBundle, NativeUpdateMetadataFailed, NativeUpdateTimedOut, NativeUpdateSwapFailed
} NativeUpdateInstallResult;

// Operate inside a private directory. Framework symlinks remain links and mode/owner
// changes never traverse them. Regular files from the archive must have private inodes.
static inline BOOL NativeUpdateNormalize(NSString *path, const struct stat *owner, uid_t user) {
    char *paths[] = {(char *)path.fileSystemRepresentation, NULL};
    FTS *walk = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, NULL);
    if (!walk) return NO;
    acl_t cleanACL = acl_init(0);
    if (!cleanACL) { fts_close(walk); return NO; }
    BOOL ok = YES;
    for (;;) {
        errno = 0;
        FTSENT *node = fts_read(walk);
        if (!node) { ok = errno == 0; break; }
        if (node->fts_info == FTS_D) continue;
        BOOL link = node->fts_info == FTS_SL || node->fts_info == FTS_SLNONE;
        if (!link && node->fts_info != FTS_DP && node->fts_info != FTS_F) { ok = NO; break; }
        if (node->fts_info == FTS_F && node->fts_statp->st_nlink != 1) { ok = NO; break; }
        if (removexattr(node->fts_accpath, "com.apple.quarantine", XATTR_NOFOLLOW) != 0 && errno != ENOATTR) { ok = NO; break; }
        if (lchown(node->fts_accpath, owner->st_uid, owner->st_gid)) { ok = NO; break; }
        if (!link) {
            mode_t mode = node->fts_statp->st_mode & 0777;
            if (owner->st_uid != user) {
                if (acl_set_link_np(node->fts_accpath, ACL_TYPE_EXTENDED, cleanACL)) { ok = NO; break; }
                mode = (node->fts_info == FTS_DP || (mode & 0111)) ? 0755 : 0644;
            }
            if (lchmod(node->fts_accpath, mode)) { ok = NO; break; }
        }
    }
    acl_free(cleanACL);
    if (fts_close(walk)) ok = NO;
    return ok;
}

static inline BOOL NativeUpdateSameObject(const struct stat *a, const struct stat *b) {
    return a->st_dev == b->st_dev && a->st_ino == b->st_ino;
}

static inline BOOL NativeUpdateHasProcesses(const struct stat *bundle) {
    int capacity = proc_listallpids(NULL, 0) + 64;
    for (;;) {
        if (capacity <= 64 || capacity > INT_MAX / (int)sizeof(pid_t)) return YES;
        NSMutableData *list = [NSMutableData dataWithLength:(NSUInteger)capacity * sizeof(pid_t)];
        pid_t *pids = list.mutableBytes;
        int count = proc_listallpids(pids, (int)list.length);
        if (count <= 0) return YES;
        if (count == capacity) { capacity += 64; continue; }
        for (int i = 0; i < count; i++) {
            if (pids[i] <= 0 || pids[i] == getpid()) continue;
            char path[PROC_PIDPATHINFO_MAXSIZE];
            if (proc_pidpath(pids[i], path, sizeof path) <= 0) continue;
            for (char *slash; (slash = strrchr(path, '/')) && slash != path;) {
                *slash = 0;
                struct stat st;
                if (stat(path, &st) == 0 && NativeUpdateSameObject(&st, bundle)) return YES;
            }
        }
        return NO;
    }
}

typedef BOOL (^NativeUpdateBusy)(const struct stat *bundle);

static inline BOOL NativeUpdateWait(const struct stat *installed, NSTimeInterval seconds, NativeUpdateBusy busy) {
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + seconds;
    while (busy(installed)) {
        if (NSProcessInfo.processInfo.systemUptime >= deadline) return NO;
        [NSThread sleepForTimeInterval:0.2];
    }
    return YES;
}

// Both ends of the swap are pinned by directory descriptors. The target must
// still be the bundle opened on entry and be free of processes at the exchange.
static inline BOOL NativeUpdateSwap(int parent, NSString *name, int extracted, NSString *candidate,
                                    const struct stat *installed, NativeUpdateBusy busy) {
    struct stat now;
    return fstatat(parent, name.fileSystemRepresentation, &now, AT_SYMLINK_NOFOLLOW) == 0 &&
        NativeUpdateSameObject(installed, &now) && !busy(installed) &&
        renameatx_np(parent, name.fileSystemRepresentation, extracted, candidate.fileSystemRepresentation,
                     RENAME_SWAP | RENAME_NOFOLLOW_ANY) == 0;
}

static inline BOOL NativeUpdateUnpack(NSString *archive, NSString *dest) {
    NSTask *ditto = [NSTask new];
    ditto.executableURL = [NSURL fileURLWithPath:@"/usr/bin/ditto"];
    ditto.arguments = @[@"-x", @"-k", archive, dest];
    ditto.environment = @{@"PATH": @"/usr/bin:/bin"};
    if (![ditto launchAndReturnError:NULL]) return NO;
    [ditto waitUntilExit];
    return ditto.terminationReason == NSTaskTerminationReasonExit && ditto.terminationStatus == 0;
}

static inline NativeUpdateInstallResult NativeUpdateStageAndExchange(int parent, const struct stat *target,
        NSString *installed, NSString *work, NSString *archive, uint64_t size, const char digest[64],
        NSString *version, NSData *envelope, uid_t user, NSTimeInterval timeout, NativeUpdateBusy busy, NativeUpdateIdentityCheck checkIdentity, NSString **oldPath) {
    int dir = work ? NativeUpdateDirectory(work.fileSystemRepresentation) : -1;
    if (dir < 0) return NativeUpdateWorkFailed;
    struct stat st;
    BOOL privateDir = !fstat(dir, &st) && st.st_dev == target->st_dev && st.st_uid == geteuid() && !(st.st_mode & 077);
    BOOL copied = privateDir && NativeUpdateReadArchive(archive.fileSystemRepresentation, size, digest, dir) == NativeUpdateArchiveOK;
    BOOL created = copied && mkdirat(dir, "extracted", 0700) == 0;
    close(dir);
    if (!privateDir || (copied && !created)) return NativeUpdateWorkFailed;
    if (!copied) return NativeUpdateInvalidArchive;

    NSString *extractPath = [work stringByAppendingPathComponent:@"extracted"];
    if (!NativeUpdateUnpack([work stringByAppendingPathComponent:@"release.zip"], extractPath)) return NativeUpdateInvalidArchive;
    NSString *candidate = NativeUpdateCandidate(extractPath, installed, version, checkIdentity);
    if (!candidate || !NativeUpdateReleaseApplies(installed, version, envelope, size, digest))
        return NativeUpdateInvalidBundle;
    if (!NativeUpdateNormalize(candidate, target, user)) return NativeUpdateMetadataFailed;
    if (!NativeUpdateWait(target, timeout, busy)) return NativeUpdateTimedOut;
    int extracted = NativeUpdateDirectory(extractPath.fileSystemRepresentation);
    if (extracted < 0) return NativeUpdateSwapFailed;
    BOOL swapped = NativeUpdateSwap(parent, installed.lastPathComponent, extracted, candidate.lastPathComponent, target, busy);
    close(extracted);
    if (!swapped) return NativeUpdateSwapFailed;
    *oldPath = candidate;
    utimensat(parent, installed.lastPathComponent.fileSystemRepresentation, NULL, AT_SYMLINK_NOFOLLOW);
    return NativeUpdateInstalled;
}

// The production entry and unprivileged harness use the same descriptor opens,
// archive validation, process checks and exchange. Create work only after the
// target is pinned; keep it until the old helper has finished relaunching.
static inline NativeUpdateInstallResult NativeUpdateInstall(NSString *installed, NSString *helper,
        NSString *(^createWork)(void), NSString *archive, uint64_t size, const char digest[64], NSString *version,
        NSData *envelope, uid_t user, NSTimeInterval timeout, NativeUpdateBusy busy, NativeUpdateIdentityCheck checkIdentity, NSString **oldPath) {
    NSString *expected = [installed stringByAppendingPathComponent:@"Contents/Helpers/native-update"];
    char canonical[PATH_MAX];
    if (![expected isEqual:helper] || ![installed.pathExtension.lowercaseString isEqual:@"app"] ||
        !realpath(helper.fileSystemRepresentation, canonical) || strcmp(canonical, helper.fileSystemRepresentation))
        return NativeUpdateBadTarget;
    int target = NativeUpdateDirectory(installed.fileSystemRepresentation);
    if (target < 0) return NativeUpdateBadTarget;
    int parent = NativeUpdateDirectory(installed.stringByDeletingLastPathComponent.fileSystemRepresentation);
    struct stat st;
    NativeUpdateInstallResult result = NativeUpdateBadTarget;
    if (parent >= 0 && !fstat(target, &st) && flock(target, LOCK_EX | LOCK_NB) == 0) {
        result = NativeUpdateStageAndExchange(parent, &st, installed, createWork(), archive, size, digest, version,
                                             envelope, user, timeout, busy, checkIdentity, oldPath);
        if (result != NativeUpdateInstalled && result != NativeUpdateTimedOut && !NativeUpdateWait(&st, timeout, busy))
            result = NativeUpdateTimedOut;
    }
    if (parent >= 0) close(parent);
    close(target);
    return result;
}
