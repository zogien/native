#pragma once
#import "identity.h"

#ifdef __cplusplus
extern "C"
#endif
int native_sdk_install_release_applies(const char *installed, const char *candidate, const char *bundle_id,
                                      const char *keys, const void *envelope, size_t length,
                                      uint64_t archive_bytes, const char *digest);

static inline BOOL NativeUpdateReleaseApplies(NSString *bundle, NSString *version, NSData *envelope,
                                             uint64_t bytes, const char *digest) {
    NSDictionary *info = NativeUpdateInfo(bundle);
    NSString *installed = info[@"CFBundleVersion"], *identifier = info[@"CFBundleIdentifier"];
    if (![installed isKindOfClass:NSString.class] || ![identifier isKindOfClass:NSString.class] || !version.length)
        return NO;
    NSString *keys = !envelope.length ? nil : [NSString stringWithContentsOfFile:[bundle stringByAppendingPathComponent:@"Contents/Resources/native-update.keys"]
                                               encoding:NSUTF8StringEncoding error:NULL];
    return native_sdk_install_release_applies(installed.UTF8String, version.UTF8String, identifier.UTF8String,
        keys.UTF8String ?: "", envelope.bytes, envelope.length, bytes, digest);
}
