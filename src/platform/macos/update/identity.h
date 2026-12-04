#pragma once
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#include <sys/stat.h>

static inline SecStaticCodeRef NativeUpdateCode(NSString *path) {
    SecStaticCodeRef code = NULL;
    if (!path.length || SecStaticCodeCreateWithPath((__bridge CFURLRef)[NSURL fileURLWithPath:path],
                                                    kSecCSDefaultFlags, &code) != errSecSuccess) return NULL;
    return code;
}

static inline BOOL NativeUpdateDeveloperID(SecStaticCodeRef code) {
    if (!code) return NO;
    SecRequirementRef req = NULL;
    if (SecRequirementCreateWithString(CFSTR("anchor apple generic and "
        "certificate 1[field.1.2.840.113635.100.6.2.6] exists and "
        "certificate leaf[field.1.2.840.113635.100.6.1.13] exists"), kSecCSDefaultFlags, &req) != errSecSuccess) return NO;
    OSStatus status = SecStaticCodeCheckValidity(code, kSecCSStrictValidate | kSecCSCheckNestedCode |
                                                      kSecCSCheckAllArchitectures, req);
    CFRelease(req);
    return status == errSecSuccess;
}

static inline NSDictionary *NativeUpdateSigningInfo(SecStaticCodeRef code) {
    CFDictionaryRef info = NULL;
    if (!code || SecCodeCopySigningInformation(code, kSecCSSigningInformation, &info) != errSecSuccess) return nil;
    return CFBridgingRelease(info);
}

// Validate both the installed designated requirement and the distribution certificate class.
static inline BOOL NativeUpdateSameIdentity(NSString *installed, NSString *candidate) {
    SecStaticCodeRef old = NativeUpdateCode(installed), update = NativeUpdateCode(candidate);
    SecRequirementRef req = NULL;
    BOOL valid = NativeUpdateDeveloperID(old) && NativeUpdateDeveloperID(update) &&
        SecCodeCopyDesignatedRequirement(old, kSecCSDefaultFlags, &req) == errSecSuccess &&
        SecStaticCodeCheckValidity(update, kSecCSStrictValidate | kSecCSCheckNestedCode |
                                          kSecCSCheckAllArchitectures, req) == errSecSuccess;
    if (old) CFRelease(old);
    if (update) CFRelease(update);
    if (req) CFRelease(req);
    return valid;
}

static inline NSDictionary *NativeUpdateInfo(NSString *path) {
    return [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"Contents/Info.plist"]];
}

typedef BOOL (*NativeUpdateIdentityCheck)(NSString *, NSString *);

static inline NSString *NativeUpdateCandidate(NSString *extracted, NSString *installed, NSString *version,
                                             NativeUpdateIdentityCheck checkIdentity) {
    NSArray *entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:extracted error:NULL];
    if (entries.count != 1) return nil;
    NSString *name = entries.firstObject;
    if (![name.pathExtension.lowercaseString isEqualToString:@"app"]) return nil;
    NSString *candidate = [extracted stringByAppendingPathComponent:name];
    struct stat st;
    if (lstat(candidate.fileSystemRepresentation, &st) || !S_ISDIR(st.st_mode)) return nil;
    NSDictionary *info = NativeUpdateInfo(candidate);
    NSString *identifier = NativeUpdateInfo(installed)[@"CFBundleIdentifier"];
    if (!identifier.length || ![identifier isEqual:info[@"CFBundleIdentifier"]] ||
        ![version isEqual:info[@"CFBundleVersion"]] || !checkIdentity(installed, candidate)) return nil;
    return candidate;
}
