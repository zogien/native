#pragma once
#import <Foundation/Foundation.h>
#include <vector>
#include "include/internal/cef_types.h"

namespace NativeSdkCefPolicy {
struct RendererPolicy {
    bool bridge = false;
    bool window_drag = false;
    int denied_media = 3;
};

// CEF may create a replacement before destroying the old browser with the
// same ID. Match handles with IsSame, since wrapper addresses also change
// across callbacks. All three callbacks run on the renderer main thread.
template<class Browser>
class RendererPolicies {
public:
    void created(Browser browser, RendererPolicy policy) {
        entries_.push_back({browser, policy});
    }

    void destroyed(Browser browser) {
        for (auto it = entries_.begin(); it != entries_.end(); ++it) {
            if (it->browser->IsSame(browser)) {
                entries_.erase(it);
                return;
            }
        }
    }

    RendererPolicy lookup(Browser browser) const {
        for (const auto& entry : entries_) {
            if (entry.browser->IsSame(browser)) return entry.policy;
        }
        return {};
    }

private:
    struct Entry { Browser browser; RendererPolicy policy; };
    std::vector<Entry> entries_;
};

// Keep CEF's two unrelated permission bit sets separate. Only device capture
// is covered by the manifest. In particular a screen share is never a camera.
enum Answer { Ask, Allow, Deny }; // WebViewPermissionPolicy
enum Download { SaveAs, DownloadsFolder, Cancel }; // WebViewDownloads

static bool primaryView(uint64_t windowId, bool child) {
    return windowId == 1 && !child;
}

// Content settings are keyed by the requesting origin. A file pattern for
// the document path does not match Chromium's file:/// permission origin.
static NSString *permissionOrigin(NSURL *page) {
    if (page.isFileURL) return @"file:///";
    if (!page.host.length || ![@[@"http", @"https"] containsObject:page.scheme.lowercaseString]) return nil;
    NSURLComponents *parts = [NSURLComponents componentsWithURL:page resolvingAgainstBaseURL:NO];
    parts.user = nil;
    parts.password = nil;
    parts.path = @"/";
    parts.query = nil;
    parts.fragment = nil;
    return parts.string;
}

static cef_permission_request_result_t multipleDownloads(int policy) {
    return policy == SaveAs || policy == DownloadsFolder ? CEF_PERMISSION_RESULT_ACCEPT : CEF_PERMISSION_RESULT_DISMISS;
}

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
