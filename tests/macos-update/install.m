#define main nativeUpdateEntry
#import "../../src/platform/macos/update/helper.m"
#undef main
#import "../../src/platform/macos/update/authorization.h"
#import "../../src/platform/macos/update/session.h"
#include <assert.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>

static BOOL localTestIdentity(NSString *installed, NSString *candidate) {
    // CI has no distribution credential. Still require a valid sealed candidate.
    (void)installed;
    SecStaticCodeRef code = NativeUpdateCode(candidate);
    BOOL valid = code && SecStaticCodeCheckValidity(code, kSecCSStrictValidate | kSecCSCheckNestedCode, NULL) == errSecSuccess;
    if (code) CFRelease(code);
    return valid;
}

static BOOL fixtureAdmin(uid_t uid) { return uid == 501; }
static BOOL noAdmin(uid_t uid) { (void)uid; return NO; }

static void checkOwnershipPolicy(void) {
    const uid_t caller = 502;
    struct stat st = {.st_uid = caller, .st_gid = 20, .st_mode = 0755};
    assert(NativeUpdateComponentTrusted(&st, caller, fixtureAdmin)); // the requesting user's own install
    st.st_uid = 503;
    assert(!NativeUpdateComponentTrusted(&st, caller, fixtureAdmin)); // another standard account
    st.st_uid = 501;
    assert(NativeUpdateComponentTrusted(&st, caller, fixtureAdmin));
    st.st_mode = 0775;
    assert(!NativeUpdateComponentTrusted(&st, caller, fixtureAdmin)); // writable by staff
    st.st_gid = 80;
    assert(NativeUpdateComponentTrusted(&st, caller, fixtureAdmin)); // writable by admin
    st.st_mode = 0777;
    assert(!NativeUpdateComponentTrusted(&st, caller, fixtureAdmin)); // writable by everyone
}

// A standard user's own Finder install: the user owns the bundle and the
// folders above it up to a root-owned ancestor, and cannot write the parent.
static void checkCallerOwnedInstall(NSString *app, BOOL distribution) {
    NSString *helper = [app stringByAppendingPathComponent:@"Contents/Helpers/native-update"];
    assert(access(app.stringByDeletingLastPathComponent.fileSystemRepresentation, W_OK));
    assert(NativeUpdateLaunchPathTrusted(helper, getuid(), noAdmin));
    assert(!NativeUpdateLaunchPathTrusted(helper, getuid() + 1, noAdmin)); // requested by another standard account
    if (distribution) assert(NativeUpdateModeForBundle(app) == NativeUpdateAuthorized);
}

static void checkSessionFiles(NSString *base, NSString *source, uint64_t size) {
    NSString *(^name)(NSString *) = ^(NSString *id) {
        return [base stringByAppendingPathComponent:[NSString stringWithFormat:@"native-update-%@-%@.zip", id, NSUUID.UUID.UUIDString]];
    };
    NSString *active = name(@"app"), *stale = name(@"app"), *other = name(@"app-other");
    NSFileHandle *lock = NativeUpdateKeepDownload(source, active, size);
    assert(lock && !NativeUpdateKeepDownload(source, active, size));
    assert(!NativeUpdateKeepDownload(source, stale, size + 1));
    int staleFd = NativeUpdateCreateArchive(stale), otherFd = NativeUpdateCreateArchive(other);
    assert(staleFd >= 0 && otherFd >= 0);
    close(staleFd);
    close(otherFd);
    NativeUpdateCleanArchives(base, @"app");
    assert(access(stale.fileSystemRepresentation, F_OK) && !access(active.fileSystemRepresentation, F_OK));
    assert([lock closeAndReturnError:NULL]);
    NativeUpdateCleanArchives(base, @"app");
    assert(access(active.fileSystemRepresentation, F_OK) && !access(other.fileSystemRepresentation, F_OK));

    NSString *marker = [base stringByAppendingPathComponent:@"result"];
    for (NSString *running in @[@"1", @"2"]) {
        assert([@"pending 1 2" writeToFile:marker atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
        NSString *versions = NativeUpdateTakeResult(marker, running);
        assert([running isEqual:@"2"] ? [versions isEqual:@"1 2"] : !versions);
        assert(!NativeUpdateTakeResult(marker, running));
    }
    assert([@"updated 1 2" writeToFile:marker atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    assert([NativeUpdateTakeResult(marker, @"2") isEqual:@"1 2"]);
}

int main(int argc, char **argv) {
    if (argc == 4 && strcmp(argv[1], "--check-caller-owned") == 0) {
        @autoreleasepool { checkCallerOwnedInstall(@(argv[2]), strcmp(argv[3], "-") != 0); }
        return 0;
    }
    if (argc == 4 && strcmp(argv[1], "--check-ineligible") == 0) {
        @autoreleasepool {
            NSString *app = @(argv[3]), *helper = [app stringByAppendingPathComponent:@"Contents/Helpers/native-update"];
            assert(!NativeUpdateSignedHelper(app, helper));
            if (!strcmp(argv[2], "certificate")) assert(!NativeUpdateSameIdentity(app, app));
        }
        return 0;
    }
    assert(argc == 5 && getuid() != 0);
    @autoreleasepool {
        NSString *base = @(argv[1]);
        NSString *target = [base stringByAppendingPathComponent:@"Installed.app"];
        NSString *helper = [target stringByAppendingPathComponent:@"Contents/Helpers/native-update"];
        NSString *archive = [base stringByAppendingPathComponent:@"release.zip"];
        NSString *identifier = NSUUID.UUID.UUIDString;
        uint64_t size = strtoull(argv[2], NULL, 10);
        BOOL distribution = strcmp(argv[4], "-") != 0;
        NativeUpdateIdentityCheck check = distribution ? NativeUpdateSameIdentity : localTestIdentity;
        NSString *(^work)(void) = ^{
            NSString *path = [base stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
            assert(!mkdir(path.fileSystemRepresentation, 0700));
            return path;
        };
        NSString *old = nil;
        NativeUpdateBusy idle = ^BOOL(const struct stat *st) { (void)st; return NO; };
        NativeUpdateInstallResult (^install)(NSString *, uint64_t, const char *, NSString *, NativeUpdateBusy, NativeUpdateIdentityCheck) =
            ^(NSString *zip, uint64_t bytes, const char *digest, NSString *version, NativeUpdateBusy busy, NativeUpdateIdentityCheck identity) {
                NSString *previous = nil;
                return NativeUpdateInstall(target, helper, work, zip, bytes, digest, version, nil, getuid()+1, 0, busy, identity, &previous);
            };
        assert(NativeUpdateModeForBundle(target) == NativeUpdateUser);
        assert(NativeUpdateModeForBundle(@"/bin/sh") == NativeUpdateNotInstalled);
        assert(NativeUpdateModeForBundle(@"/tmp/AppTranslocation/example.app") == NativeUpdateReadOnly);
        assert(NativeUpdateModeForBundle([base stringByAppendingPathComponent:@"Missing.app"]) == NativeUpdateReadOnly);
        checkOwnershipPolicy();
        assert(!NativeUpdateLaunchPathTrusted(helper, getuid(), fixtureAdmin)); // fixture under world-writable /private/tmp
        assert(NativeUpdateLaunchPathTrusted(@"/bin/ls", getuid(), NativeUpdateAdminOwner));
        assert(!NativeUpdateDeveloperID(NULL));
        if (![NSFileManager.defaultManager fileExistsAtPath:@"/System/Applications/Calculator.app"])
            assert(NativeUpdateModeForBundle(@"/System/Library/CoreServices/Finder.app") == NativeUpdateReadOnly);
        else assert(NativeUpdateModeForBundle(@"/System/Applications/Calculator.app") == NativeUpdateReadOnly);

        checkSessionFiles(base, archive, size);
        assert(NativeUpdateSignedHelper(target, helper) == distribution);
        assert(!NativeUpdateSignedHelper(target, [target stringByAppendingPathComponent:@"absent"]));
        assert(!NativeUpdateLaunchPathTrusted(@"relative", getuid(), fixtureAdmin));
        assert(!chmod(target.fileSystemRepresentation, 0555));
        assert(NativeUpdateModeForBundle(target) == NativeUpdateReadOnly);
        assert(!chmod(target.fileSystemRepresentation, 0755));
        assert(!chmod(base.fileSystemRepresentation, 0555));
        assert(NativeUpdateModeForBundle(target) == NativeUpdateReadOnly);
        assert(!chmod(base.fileSystemRepresentation, 0700));

        // Use the same private directory and locks as the launchd entry.
        int lock = -1;
        NSString *prefixWork = createWork(identifier, getuid(), &lock);
        assert(prefixWork && lock >= 0);
        NSString *unrelated = [prefixWork stringByAppendingString:@"-other"];
        assert(!mkdir(unrelated.fileSystemRepresentation, 0700));
        int secondLock = -1;
        NSString *parallel = createWork(identifier, getuid(), &secondLock);
        assert(parallel && [NSFileManager.defaultManager fileExistsAtPath:prefixWork]);
        close(secondLock);
        close(lock);
        NSString *next = createWork(identifier, getuid(), &lock);
        assert(next && ![NSFileManager.defaultManager fileExistsAtPath:prefixWork] &&
               [NSFileManager.defaultManager fileExistsAtPath:unrelated]);
        removefile(next.fileSystemRepresentation, NULL, REMOVEFILE_RECURSIVE);
        rmdir(unrelated.fileSystemRepresentation);
        close(lock);

        assert(install(archive, size+1, argv[3], @"2.0.0", idle, check) == NativeUpdateInvalidArchive);
        char bad[65]; memset(bad, '0', 64); bad[64] = 0;
        assert(install(archive, size, bad, @"2.0.0", idle, check) == NativeUpdateInvalidArchive);
        NSString *fifo = [base stringByAppendingPathComponent:@"fifo"];
        assert(!mkfifo(fifo.fileSystemRepresentation, 0600));
        assert(install(fifo, size, argv[3], @"2.0.0", idle, check) == NativeUpdateInvalidArchive);
        NSString *zipLink = [base stringByAppendingPathComponent:@"release-link"];
        assert(!symlink(archive.fileSystemRepresentation, zipLink.fileSystemRepresentation));
        assert(install(zipLink, size, argv[3], @"2.0.0", idle, check) == NativeUpdateInvalidArchive);
        assert(install(base, size, argv[3], @"2.0.0", idle, check) == NativeUpdateInvalidArchive);
        assert(install(archive, size, argv[3], @"wrong", idle, check) == NativeUpdateInvalidBundle);
        NSString *plist = [target stringByAppendingPathComponent:@"Contents/Info.plist"];
        NSData *originalPlist = [NSData dataWithContentsOfFile:plist];
        NSMutableDictionary *otherID = [NativeUpdateInfo(target) mutableCopy];
        otherID[@"CFBundleIdentifier"] = @"dev.native-sdk.different";
        assert([otherID writeToFile:plist atomically:YES]);
        assert(install(archive, size, argv[3], @"2.0.0", idle, check) == NativeUpdateInvalidBundle);
        assert([originalPlist writeToFile:plist atomically:YES]);
        if (!distribution) assert(install(archive, size, argv[3], @"2.0.0", idle, NativeUpdateSameIdentity) == NativeUpdateInvalidBundle);

        NSString *alias = [base stringByAppendingPathComponent:@"Alias.app"];
        assert(!symlink(target.fileSystemRepresentation, alias.fileSystemRepresentation));
        assert(NativeUpdateInstall(alias, [alias stringByAppendingPathComponent:@"Contents/Helpers/native-update"],
            work, archive, size, argv[3], @"2.0.0", nil, getuid(), 0, idle, check, &old) == NativeUpdateBadTarget);
        NSString *parentAlias = [base stringByAppendingPathComponent:@"parent"];
        assert(!symlink(base.fileSystemRepresentation, parentAlias.fileSystemRepresentation));
        NSString *viaParent = [parentAlias stringByAppendingPathComponent:@"Installed.app"];
        assert(NativeUpdateInstall(viaParent, [viaParent stringByAppendingPathComponent:@"Contents/Helpers/native-update"],
            work, archive, size, argv[3], @"2.0.0", nil, getuid(), 0, idle, check, &old) == NativeUpdateBadTarget);
        assert(NativeUpdateInstall(target, @"/bin/ls", work, archive, size, argv[3], @"2.0.0", nil, getuid(), 0, idle, check, &old) == NativeUpdateBadTarget);

        pid_t pid;
        NSString *exe = [target stringByAppendingPathComponent:@"Contents/MacOS/probe"];
        char *args[] = {(char *)exe.fileSystemRepresentation, NULL}, *env[] = {NULL};
        assert(!posix_spawn(&pid, args[0], NULL, NULL, args, env));
        struct stat installed;
        assert(!stat(target.fileSystemRepresentation, &installed));
        BOOL found = NativeUpdateHasProcesses(&installed);
        if (found) assert(install(archive, size, argv[3], @"2.0.0", ^BOOL(const struct stat *st) {
            return NativeUpdateHasProcesses(st);
        }, check) == NativeUpdateTimedOut);
        kill(pid, SIGTERM);
        waitpid(pid, NULL, 0);
        assert(found);
        __block unsigned scans = 0;
        assert(install(archive, size, argv[3], @"2.0.0", ^BOOL(const struct stat *st) {
            (void)st; return ++scans == 2;
        }, check) == NativeUpdateSwapFailed);
        assert([NativeUpdateInfo(target)[@"CFBundleVersion"] isEqual:@"1.0.0"]);
        // Force renameatx_np itself to fail and verify both versions remain intact.
        scans = 0;
        assert(install(archive, size, argv[3], @"2.0.0", ^BOOL(const struct stat *st) {
            (void)st;
            if (++scans == 2) assert(!chmod(base.fileSystemRepresentation, 0555));
            return NO;
        }, check) == NativeUpdateSwapFailed);
        assert(!chmod(base.fileSystemRepresentation, 0700));
        assert([NativeUpdateInfo(target)[@"CFBundleVersion"] isEqual:@"1.0.0"]);
        assert(NativeUpdateInstall(target, helper, work, archive, size, argv[3], @"2.0.0", nil, getuid()+1, 0, idle, check, &old) == NativeUpdateInstalled);
        assert([NativeUpdateInfo(target)[@"CFBundleVersion"] isEqual:@"2.0.0"]);
        assert([NativeUpdateInfo(old)[@"CFBundleVersion"] isEqual:@"1.0.0"]);
        assert(!NativeUpdateReleaseApplies(target, @"1.0.0", nil, size, argv[3]));
        assert(!NativeUpdateReleaseApplies(target, @"2.0.0", nil, size, argv[3]));
        struct stat executable, resource;
        assert(!stat([target stringByAppendingPathComponent:@"Contents/Resources/executable"].fileSystemRepresentation, &executable));
        assert(!stat([target stringByAppendingPathComponent:@"Contents/Resources/data"].fileSystemRepresentation, &resource));
        assert((executable.st_mode & 07777) == 0755 && (resource.st_mode & 07777) == 0644);
        puts("Installer opened, verified and exchanged the fixture; failure cases preserved v1.");
    }
}
