#pragma once
#import "install.h"
#import "eligibility.h"
#import <Security/Authorization.h>
#import <ServiceManagement/ServiceManagement.h>
#include <dlfcn.h>

static inline OSStatus NativeUpdateAcquire(AuthorizationRef *auth) {
    OSStatus result = AuthorizationCreate(NULL, kAuthorizationEmptyEnvironment, kAuthorizationFlagDefaults, auth);
    if (result == errAuthorizationSuccess) {
        AuthorizationItem item = {kSMRightModifySystemDaemons, 0, NULL, 0};
        AuthorizationRights rights = {1, &item};
        result = AuthorizationCopyRights(*auth, &rights, kAuthorizationEmptyEnvironment,
            kAuthorizationFlagInteractionAllowed | kAuthorizationFlagExtendRights | kAuthorizationFlagPreAuthorize, NULL);
    }
    if (result != errAuthorizationSuccess && *auth) {
        AuthorizationFree(*auth, kAuthorizationFlagDefaults);
        *auth = NULL;
    }
    return result;
}

static inline BOOL NativeUpdateSubmit(AuthorizationRef auth, NSString *path, NSString *archive,
                                      uint64_t size, NSString *digest, NSString *version, NSData *envelope) {
    if (NativeUpdateModeForBundle(path) != NativeUpdateAuthorized) return NO;
    // AppKit is also built by existing generated projects. Load the same
    // system framework as the launch-at-login code without changing their link flags.
    static void *framework;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        framework = dlopen("/System/Library/Frameworks/ServiceManagement.framework/ServiceManagement", RTLD_LOCAL | RTLD_LAZY);
    });
    if (!framework) return NO;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    __typeof__(&SMJobRemove) removeJob = dlsym(framework, "SMJobRemove");
    __typeof__(&SMJobSubmit) submitJob = dlsym(framework, "SMJobSubmit");
#pragma clang diagnostic pop
    const CFStringRef *domain = dlsym(framework, "kSMDomainSystemLaunchd");
    if (!domain || !*domain || !removeJob || !submitJob) return NO;
    NSString *uid = @(getuid()).stringValue;
    NSString *label = [NSString stringWithFormat:@"%@.native-update.%@", NativeUpdateInfo(path)[@"CFBundleIdentifier"], uid];
    NSArray *args = @[[path stringByAppendingPathComponent:@"Contents/Helpers/native-update"],
                      path, archive, @(size).stringValue, digest, version, uid, [envelope base64EncodedStringWithOptions:0] ?: @""];
    NSDictionary *job = @{@"Label":label, @"ProgramArguments":args, @"RunAtLoad":@YES, @"LaunchOnlyOnce":@YES,
                          @"ProcessType":@"Interactive", @"EnableTransactions":@NO};
    removeJob(*domain, (__bridge CFStringRef)label, auth, true, NULL);
    return submitJob(*domain, (__bridge CFDictionaryRef)job, auth, NULL);
}

static inline BOOL NativeUpdateValidateZip(NSString *archive, NSString *installed, NSString *version) {
    NSString *work = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSFileManager *manager = NSFileManager.defaultManager;
    if (![manager createDirectoryAtPath:work withIntermediateDirectories:NO attributes:@{NSFilePosixPermissions:@0700} error:NULL]) return NO;
    BOOL valid = NativeUpdateUnpack(archive, work) && NativeUpdateCandidate(work, installed, version, NativeUpdateSameIdentity) != nil;
    [manager removeItemAtPath:work error:NULL];
    return valid;
}
