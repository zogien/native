#pragma once
#import <Foundation/Foundation.h>
#include "include/internal/cef_types.h"

// Keep CEF's two unrelated permission bit sets separate. Only device capture
// is covered by the manifest. In particular a screen share is never a camera.
namespace NativeSdkCefPolicy {
enum Answer { Ask, Allow, Deny }; // WebViewPermissionPolicy
enum Download { SaveAs, DownloadsFolder, Cancel }; // WebViewDownloads

static uint32_t mediaTypes(uint32_t media) {
    if (media & ~(CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE | CEF_MEDIA_PERMISSION_DEVICE_VIDEO_CAPTURE)) return 0;
    uint32_t types = 0;
    if (media & CEF_MEDIA_PERMISSION_DEVICE_VIDEO_CAPTURE) types |= CEF_PERMISSION_TYPE_CAMERA_STREAM;
    if (media & CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE) types |= CEF_PERMISSION_TYPE_MIC_STREAM;
    return types;
}

struct Permissions {
    int camera, microphone, geolocation, notifications, clipboard;

    Answer answer(uint32_t types) const {
        if (!types) return Deny;
        Answer result = Allow;
        auto check = [&](uint32_t bit, int policy) {
            if (!(types & bit)) return;
            types &= ~bit;
            if (policy == Ask && result == Allow) result = Ask;
            if (policy != Allow && policy != Ask) result = Deny;
        };
        check(CEF_PERMISSION_TYPE_CAMERA_STREAM, camera);
        check(CEF_PERMISSION_TYPE_MIC_STREAM, microphone);
        check(CEF_PERMISSION_TYPE_GEOLOCATION, geolocation);
        check(CEF_PERMISSION_TYPE_NOTIFICATIONS, notifications);
        check(CEF_PERMISSION_TYPE_CLIPBOARD, clipboard);
        return types ? Deny : result;
    }
};

static NSString *fileName(NSString *suggestion) {
    NSString *name = suggestion.lastPathComponent;
    return !name.length || [@[@".", @"..", @"/"] containsObject:name] ? @"download" : name;
}

static NSString *numberedName(NSString *name, NSUInteger number) {
    NSRange dot = [name rangeOfString:@"." options:NSBackwardsSearch];
    NSUInteger split = dot.location == NSNotFound || !dot.location ? name.length : dot.location;
    return [NSString stringWithFormat:@"%@ (%lu)%@", [name substringToIndex:split],
                     (unsigned long)number, [name substringFromIndex:split]];
}

static NSString *reportedURL(NSString *url) {
    if ([url.lowercaseString hasPrefix:@"data:"]) {
        NSRange comma = [url rangeOfString:@","];
        if (comma.location != NSNotFound) return [url substringToIndex:comma.location];
    }
    return url;
}
} // namespace NativeSdkCefPolicy
