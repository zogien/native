#import "cef_webview_policies.h"
#include <cassert>

// Different C++ wrappers can refer to one browser. Two live browsers can
// also have the same numeric ID while a navigation replaces the old one.
struct TestBrowser {
    int handle;
    int GetIdentifier() const { return 1; }
    bool IsSame(const TestBrowser *other) const { return handle == other->handle; }
};

int main() {
    @autoreleasepool {
        using namespace NativeSdkCefPolicy;
        TestBrowser old{1}, oldWrapper{1}, current{2}, currentWrapper{2};
        RendererPolicies<TestBrowser *> policies;
        policies.created(&old, {false, true, 3});
        policies.created(&current, {true, false, 1});
        assert(!policies.lookup(&oldWrapper).bridge);
        assert(policies.lookup(&oldWrapper).window_drag);
        policies.destroyed(&oldWrapper);
        const auto replacement = policies.lookup(&currentWrapper);
        assert(replacement.bridge && !replacement.window_drag && replacement.denied_media == 1);
        policies.destroyed(&current);
        const auto missing = policies.lookup(&currentWrapper);
        assert(!missing.bridge && !missing.window_drag && missing.denied_media == 3);

        Permissions p{};
        const uint32_t camera = CEF_PERMISSION_TYPE_CAMERA_STREAM;
        const uint32_t mic = CEF_PERMISSION_TYPE_MIC_STREAM;
        assert([permissionOrigin([NSURL URLWithString:@"file:///Applications/Example.app/Contents/Resources/assets/index.html"]) isEqual:@"file:///"]);
        assert([permissionOrigin([NSURL URLWithString:@"http://127.0.0.1:5173/path?query#hash"]) isEqual:@"http://127.0.0.1:5173/"]);
        assert([permissionOrigin([NSURL URLWithString:@"https://user:password@example.com/page"]) isEqual:@"https://example.com/"]);
        assert(!permissionOrigin([NSURL URLWithString:@"about:blank"]));
        assert(!permissionOrigin([NSURL URLWithString:@"https:/relative"]));
        assert(primaryView(1, false));
        assert(!primaryView(1, true));
        assert(!primaryView(2, false));
        assert(multipleDownloads(SaveAs) == CEF_PERMISSION_RESULT_ACCEPT);
        assert(multipleDownloads(DownloadsFolder) == CEF_PERMISSION_RESULT_ACCEPT);
        assert(multipleDownloads(Cancel) == CEF_PERMISSION_RESULT_DISMISS);
        for (int a : {Ask, Allow, Deny}) {
            for (int b : {Ask, Allow, Deny}) {
                p = {a, b, a, b, a};
                assert(p.answer(camera) == a);
                assert(p.answer(mic) == b);
                assert(p.answer(camera | mic) == ((a == Deny || b == Deny) ? Deny :
                                                  (a == Allow && b == Allow) ? Allow : Ask));
                assert(p.answer(CEF_PERMISSION_TYPE_GEOLOCATION) == a);
                assert(p.answer(CEF_PERMISSION_TYPE_NOTIFICATIONS) == b);
                assert(p.answer(CEF_PERMISSION_TYPE_CLIPBOARD) == a);
                assert(p.answer(camera | CEF_PERMISSION_TYPE_POINTER_LOCK) == Deny);
                assert(p.answer(camera | CEF_PERMISSION_TYPE_MULTIPLE_DOWNLOADS) == Deny);
                assert(p.answer(0) == Deny);
            }
        }
        assert(mediaTypes(CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE | CEF_MEDIA_PERMISSION_DEVICE_VIDEO_CAPTURE) == (mic | camera));
        assert(mediaTypes(CEF_MEDIA_PERMISSION_DESKTOP_VIDEO_CAPTURE | CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE) == 0);
        assert([fileName(@"../unsafe.csv") isEqual:@"unsafe.csv"]);
        assert([fileName(@"..") isEqual:@"download"]);
        assert([numberedName(@"report.csv", 1) isEqual:@"report (1).csv"]);
        assert([numberedName(@".hidden", 2) isEqual:@".hidden (2)"]);
        assert([reportedURL(@"data:text/plain,secret") isEqual:@"data:text/plain"]);
        assert([reportedURL(@"https://example.com/a,b") isEqual:@"https://example.com/a,b"]);
    }
}
