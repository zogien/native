#pragma once
#import "identity.h"
#include <fcntl.h>
#include <membership.h>
#include <sys/acl.h>
#include <sys/mount.h>

static inline BOOL NativeUpdateAdminOwner(uid_t uid) {
    if (uid == 0) return YES;
    uuid_t user, admin;
    int member = 0;
    return mbr_uid_to_uuid(uid, user) == 0 && mbr_gid_to_uuid(80, admin) == 0 &&
        mbr_check_membership(user, admin, &member) == 0 && member;
}

static inline BOOL NativeUpdateACLCanWrite(acl_entry_t entry) {
    acl_tag_t tag;
    acl_permset_t permissions;
    if (acl_get_tag_type(entry, &tag)) return YES;
    if (tag != ACL_EXTENDED_ALLOW) return NO;
    if (acl_get_permset(entry, &permissions)) return YES;
    const acl_perm_t writes[] = { ACL_WRITE_DATA, ACL_APPEND_DATA, ACL_DELETE, ACL_DELETE_CHILD,
        ACL_WRITE_ATTRIBUTES, ACL_WRITE_EXTATTRIBUTES, ACL_WRITE_SECURITY, ACL_CHANGE_OWNER };
    for (size_t i = 0; i < sizeof(writes) / sizeof(*writes); i++) {
        if (acl_get_perm_np(permissions, writes[i]) != 0) return YES;
    }
    return NO;
}

// launchd opens ProgramArguments[0] after authorization. Only root/admin
// installation paths can be relied upon not to be replaced by another ordinary
// account in that interval. Check every ancestor, including the helper itself.
static inline BOOL NativeUpdateProtectedLaunchPath(NSString *path) {
    if (!path.isAbsolutePath) return NO;
    for (NSString *part = path; ; part = part.stringByDeletingLastPathComponent) {
        int fd = open(part.fileSystemRepresentation, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY);
        if (fd < 0) return NO;
        struct stat st;
        BOOL safe = !fstat(fd, &st) && NativeUpdateAdminOwner(st.st_uid) && !(st.st_mode & S_IWOTH) &&
            (!(st.st_mode & S_IWGRP) || st.st_gid == 0 || st.st_gid == 80);
        acl_t acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED);
        if (!acl && errno != ENOENT) safe = NO;
        if (acl) {
            acl_entry_t entry;
            for (int n = ACL_FIRST_ENTRY; !acl_get_entry(acl, n, &entry); n = ACL_NEXT_ENTRY) {
                if (NativeUpdateACLCanWrite(entry)) { safe = NO; break; }
            }
            acl_free(acl);
        }
        close(fd);
        if (!safe) return NO;
        if ([part isEqual:@"/"]) return YES;
        if (part.length <= 1) return NO;
    }
}

static inline BOOL NativeUpdateSignedHelper(NSString *path, NSString *helper) {
    SecStaticCodeRef app = NativeUpdateCode(path), tool = NativeUpdateCode(helper);
    NSDictionary *info = NativeUpdateSigningInfo(app), *toolInfo = NativeUpdateSigningInfo(tool);
    NSString *team = info[(__bridge NSString *)kSecCodeInfoTeamIdentifier];
    NSString *identifier = NativeUpdateInfo(path)[@"CFBundleIdentifier"];
    BOOL eligible = NativeUpdateDeveloperID(app) && NativeUpdateDeveloperID(tool) &&
        ![info[(__bridge NSString *)kSecCodeInfoEntitlementsDict][@"com.apple.security.app-sandbox"] boolValue] &&
        team.length && [team isEqual:toolInfo[(__bridge NSString *)kSecCodeInfoTeamIdentifier]] &&
        [[identifier stringByAppendingString:@".native-update"] isEqual:toolInfo[(__bridge NSString *)kSecCodeInfoIdentifier]];
    if (app) CFRelease(app);
    if (tool) CFRelease(tool);
    return eligible;
}

typedef enum { NativeUpdateUser, NativeUpdateNotInstalled, NativeUpdateReadOnly, NativeUpdateAuthorized } NativeUpdateMode;

static inline NativeUpdateMode NativeUpdateModeForBundle(NSString *path) {
    if (![path.pathExtension.lowercaseString isEqual:@"app"]) return NativeUpdateNotInstalled;
    if ([path containsString:@"/AppTranslocation/"]) return NativeUpdateReadOnly;
    struct stat installed, data;
    struct statfs volume;
    if (lstat(path.fileSystemRepresentation, &installed)) return NativeUpdateReadOnly;
    if (!S_ISDIR(installed.st_mode)) return NativeUpdateReadOnly;
    if (installed.st_uid == getuid() && !access(path.fileSystemRepresentation, W_OK) &&
        !access(path.stringByDeletingLastPathComponent.fileSystemRepresentation, W_OK)) return NativeUpdateUser;
    char canonical[PATH_MAX];
    if (!realpath(path.fileSystemRepresentation, canonical) ||
        strcmp(canonical, path.fileSystemRepresentation) || stat("/private/var", &data) ||
        installed.st_dev != data.st_dev || statfs(canonical, &volume) || (volume.f_flags & MNT_RDONLY)) return NativeUpdateReadOnly;
    NSString *helper = [path stringByAppendingPathComponent:@"Contents/Helpers/native-update"];
    if (!NativeUpdateProtectedLaunchPath(helper)) return NativeUpdateReadOnly;
    return NativeUpdateSignedHelper(path, helper) ? NativeUpdateAuthorized : NativeUpdateReadOnly;
}
