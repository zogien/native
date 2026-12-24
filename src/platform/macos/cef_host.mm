#import "cef_availability.h"
#import "appkit_host.h"
#import "cef_webview_policies.h"
#import <AVFoundation/AVFoundation.h>
#include <sys/stat.h>
#import "window_controls.h"
#import "update/controller.h"
#import "alert_buttons.h"
#import "sheet_parent.h"
#import "open_path.h"
#include "web_engine_version.h"
#import "open_urls.h"
#import "user_notifications.h"

#import <AppKit/AppKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dispatch/dispatch.h>
#import <ImageIO/ImageIO.h>
#import <Security/Security.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <crt_externs.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../ios/apple_image_fit.h"

#include "include/cef_app.h"
#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "include/cef_drag_handler.h"
#include "../webview_window_drag.h"
#include "../webview_launches.h"
#include "../external_url_policy.h"
#include "include/cef_command_line.h"
#include "include/cef_application_mac.h"
#include "include/cef_focus_handler.h"
#include "include/cef_load_handler.h"
#include "include/cef_process_message.h"
#include "include/cef_values.h"
#if __has_include("include/cef_version_info.h")
#include "include/cef_version_info.h"
#else
#include "include/cef_version.h"
#endif
#include "include/cef_v8.h"
#include "include/wrapper/cef_library_loader.h"
#include <math.h>
#include <map>
#include <vector>

#ifndef NATIVE_SDK_CEF_DIR
#define NATIVE_SDK_CEF_DIR "third_party/cef/macos"
#endif

@class NativeSdkChromiumHost;
@class NativeSdkChromiumWindowDelegate;

@interface NativeSdkChromiumApplication : NSApplication <CefAppProtocol>
@property(nonatomic, assign) BOOL handlingSendEvent;
@end

// These objects own only continuations, never a CefDownloadItem or a frame.
// Closing a view can race a sheet completion or the system's privacy prompt.
@interface NativeSdkCefPermission : NSObject
@property(nonatomic, strong) NSAlert *alert;
@property(nonatomic, weak) NSWindow *sheetParent;
@property(nonatomic, strong) NSNumber *promptId;
@property(nonatomic, copy) void (^reply)(cef_permission_request_result_t);
- (void)finish:(cef_permission_request_result_t)result;
- (void)authorizeDevices:(uint32_t)types;
@end

@implementation NativeSdkCefPermission
- (void)finish:(cef_permission_request_result_t)result {
    void (^reply)(cef_permission_request_result_t) = self.reply;
    self.reply = nil;
    NSWindow *sheet = self.alert.window;
    self.alert = nil;
    if (sheet && self.sheetParent) {
        [self.sheetParent endSheet:sheet returnCode:NSModalResponseCancel];
    } else if (sheet && NSApp.modalWindow == sheet) {
        [NSApp stopModalWithCode:NSModalResponseCancel];
        NativeSdkPostEmptyEvent();
    }
    self.sheetParent = nil;
    if (reply) reply(result);
}

- (void)authorizeDevices:(uint32_t)types {
    if (!self.reply) return;
    for (uint32_t bit : {CEF_PERMISSION_TYPE_CAMERA_STREAM, CEF_PERMISSION_TYPE_MIC_STREAM}) {
        if (!(types & bit)) continue;
        AVMediaType device = bit == CEF_PERMISSION_TYPE_CAMERA_STREAM ? AVMediaTypeVideo : AVMediaTypeAudio;
        NSString *key = bit == CEF_PERMISSION_TYPE_CAMERA_STREAM ? @"NSCameraUsageDescription" : @"NSMicrophoneUsageDescription";
        if (![[NSBundle.mainBundle objectForInfoDictionaryKey:key] length]) {
            [self finish:CEF_PERMISSION_RESULT_DENY];
            return;
        }
        AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:device];
        if (status == AVAuthorizationStatusAuthorized) continue;
        if (status != AVAuthorizationStatusNotDetermined) {
            [self finish:CEF_PERMISSION_RESULT_DENY];
            return;
        }
        [AVCaptureDevice requestAccessForMediaType:device completionHandler:^(BOOL granted) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (granted) [self authorizeDevices:types & ~bit];
                else [self finish:CEF_PERMISSION_RESULT_DENY];
            });
        }];
        return;
    }
    [self finish:CEF_PERMISSION_RESULT_ACCEPT];
}
@end

// Wire order of WebViewDownloadState.
typedef NS_ENUM(int, NativeSdkCefDownloadState) {
    DownloadStarted, DownloadCompleted, DownloadFailed, DownloadCancelled
};

@interface NativeSdkCefDownload : NSObject
@property(nonatomic, weak) NativeSdkChromiumHost *host;
@property(nonatomic) uint32_t identifier;
@property(nonatomic) int browserId;
@property(nonatomic) uint64_t windowId;
@property(nonatomic, strong) NSString *label;
@property(nonatomic, strong) NSString *url;
@property(nonatomic, strong) NSURL *destination;
@property(nonatomic, strong) NSSavePanel *panel;
@property(nonatomic, weak) NSWindow *sheetParent;
@property(nonatomic) CefRefPtr<CefBeforeDownloadCallback> choose;
@property(nonatomic) CefRefPtr<CefDownloadItemCallback> transfer;
@property(nonatomic) BOOL deliveringStarted;
- (void)beginWithName:(NSString *)name;
- (void)end:(NativeSdkCefDownloadState)state;
@end

namespace {

static const char *kBridgeMessageName = "native_sdk_bridge";
static const char *kBridgeEnabledExtraInfo = "nativeSdkBridgeEnabled";
static constexpr char kCefChildArgument[] = "--native-sdk-cef-child";
static const uint32_t NativeSdkShortcutModifierPrimary = 1u << 0;
static const uint32_t NativeSdkShortcutModifierCommand = 1u << 1;
static const uint32_t NativeSdkShortcutModifierControl = 1u << 2;
static const uint32_t NativeSdkShortcutModifierOption = 1u << 3;
static const uint32_t NativeSdkShortcutModifierShift = 1u << 4;

// Class lookup alone does not load ServiceManagement. Load the framework
// explicitly on first use, then keep resolving SMAppService dynamically so
// hosts on older macOS releases report unsupported.
static id NativeSdkMainAppService(void) {
    static void *serviceManagementHandle = NULL;
    static dispatch_once_t serviceManagementOnce;
    dispatch_once(&serviceManagementOnce, ^{
        serviceManagementHandle = dlopen(
            "/System/Library/Frameworks/ServiceManagement.framework/ServiceManagement",
            RTLD_LAZY | RTLD_LOCAL);
    });
    if (!serviceManagementHandle) return nil;
    Class serviceClass = NSClassFromString(@"SMAppService");
    SEL selector = NSSelectorFromString(@"mainApp");
    if (!serviceClass || ![serviceClass respondsToSelector:selector]) return nil;
    IMP implementation = [serviceClass methodForSelector:selector];
    return ((id (*)(id, SEL))implementation)(serviceClass, selector);
}

static int NativeSdkLaunchAtLoginStatus(void) {
    id service = NativeSdkMainAppService();
    SEL selector = NSSelectorFromString(@"status");
    if (!service || ![service respondsToSelector:selector]) return -1;
    IMP implementation = [service methodForSelector:selector];
    return (int)((NSInteger (*)(id, SEL))implementation)(service, selector);
}

static int NativeSdkSetLaunchAtLogin(BOOL enabled) {
    id service = NativeSdkMainAppService();
    if (!service) return -1;
    int before = NativeSdkLaunchAtLoginStatus();
    // Requires-approval is already registered in the requested enabled
    // direction. Re-registering it returns kSMErrorAlreadyRegistered or
    // kSMErrorLaunchDeniedByUser instead of advancing the user's consent.
    if ((enabled && (before == 1 || before == 2)) || (!enabled && before == 0)) return before;
    SEL selector = NSSelectorFromString(enabled ? @"registerAndReturnError:" : @"unregisterAndReturnError:");
    if (![service respondsToSelector:selector]) return -1;
    NSError *error = nil;
    IMP implementation = [service methodForSelector:selector];
    BOOL succeeded = ((BOOL (*)(id, SEL, NSError **))implementation)(service, selector, &error);
    // -1 is reserved for an unavailable service/API. A supported service
    // refusing the operation is a real failure so the TypeScript effect can
    // distinguish "failed" from "unsupported".
    return succeeded ? NativeSdkLaunchAtLoginStatus() : -2;
}
static const char *NativeSdkCefBridgeScript();
static NSScreen *NativeSdkPrimaryScreen(void);
static NSScreen *NativeSdkScreenForFrame(NSRect frame);
static NSRect NativeSdkConstrainFrameToScreen(NSRect frame, NSScreen *screen);
static NSRect NativeSdkConstrainFrame(NSRect frame);
static NSRect NativeSdkCenterFrameOnScreen(NSRect frame, NSScreen *screen);
static NSString *NativeSdkResolvedAssetRoot(NSString *rootPath);
static NSURL *NativeSdkAssetEntryFileURL(NSString *rootPath, NSString *entryPath);
static NSString *NativeSdkSafeAssetPath(NSURL *url, NSString *entryPath);
static NSArray<NSString *> *NativeSdkPolicyListFromBytes(const char *bytes, size_t len, NSArray<NSString *> *fallback);
static NSString *NativeSdkAbsolutePath(NSString *path);
static NSString *NativeSdkExistingPath(NSString *path);
static NSString *NativeSdkCefFrameworkPath(void);
static NSString *NativeSdkOriginForURL(NSURL *url);
static BOOL NativeSdkPolicyListMatches(NSArray<NSString *> *values, NSURL *url);
static BOOL NativeSdkExternalURLListMatches(NSArray<NSString *> *values, NSURL *url);
static NSString *NativeSdkShortcutKeyForEvent(NSEvent *event);
static BOOL NativeSdkShortcutUsesImplicitShift(NSString *key, NSEvent *event);
static BOOL NativeSdkShortcutModifiersMatch(uint32_t shortcutModifiers, NSEventModifierFlags eventModifiers, BOOL allowImplicitShift);

static NSString *NativeSdkStringFromBytes(const char *bytes, size_t len) {
    if (!bytes || len == 0) return nil;
    return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
}

static uint64_t NativeSdkChromiumTimestampNanoseconds(void) {
    return (uint64_t)([[NSDate date] timeIntervalSince1970] * 1000000000.0);
}

static NSString *NativeSdkPasteboardTypeForMime(const char *mime_type, size_t mime_type_len) {
    NSString *mime = NativeSdkStringFromBytes(mime_type, mime_type_len).lowercaseString;
    if ([mime isEqualToString:@"text"] || [mime isEqualToString:@"text/plain"]) return NSPasteboardTypeString;
    if ([mime isEqualToString:@"text/html"]) return NSPasteboardTypeHTML;
    if ([mime isEqualToString:@"text/rtf"] || [mime isEqualToString:@"application/rtf"]) return NSPasteboardTypeRTF;
    return nil;
}

static NSMutableDictionary *NativeSdkCredentialQuery(NSString *service, NSString *account) {
    return [@{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: service,
        (__bridge id)kSecAttrAccount: account,
    } mutableCopy];
}

static int NativeSdkCredentialStatus(OSStatus status, int missingCode) {
    if (status == errSecSuccess) return 1;
    if (status == errSecItemNotFound) return missingCode;
    if (status == errSecInteractionNotAllowed || status == errSecNotAvailable) return -2;
    if (status == errSecAuthFailed || status == errSecUserCanceled || status == errSecMissingEntitlement) return -3;
    return -1;
}

class NativeSdkCefBridgeV8Handler final : public CefV8Handler {
public:
    bool Execute(const CefString& name, CefRefPtr<CefV8Value> object, const CefV8ValueList& arguments, CefRefPtr<CefV8Value>& retval, CefString& exception) override {
        (void)object;
        if (name == "postMessage" && arguments.size() == 1 && arguments[0]->IsString()) {
            CefRefPtr<CefProcessMessage> message = CefProcessMessage::Create(kBridgeMessageName);
            message->GetArgumentList()->SetString(0, arguments[0]->GetStringValue());
            CefV8Context::GetCurrentContext()->GetFrame()->SendProcessMessage(PID_BROWSER, message);
            retval = CefV8Value::CreateBool(true);
            return true;
        }
        exception = "Invalid native-sdk bridge message";
        return true;
    }

private:
    IMPLEMENT_REFCOUNTING(NativeSdkCefBridgeV8Handler);
};

class NativeSdkCefClient final : public CefClient, public CefLifeSpanHandler, public CefLoadHandler, public CefDisplayHandler, public CefRequestHandler, public CefFocusHandler, public CefDragHandler, public CefPermissionHandler, public CefDownloadHandler {
public:
    explicit NativeSdkCefClient(NativeSdkChromiumHost *host, uint64_t window_id, bool window_drag_regions) : host_(host), window_id_(window_id), window_drag_regions_(window_drag_regions) {}
    NativeSdkCefClient(NativeSdkChromiumHost *host, uint64_t window_id, std::string webview_key, uint64_t webview_generation, bool bridge_enabled, bool window_drag_regions) : host_(host), window_id_(window_id), webview_key_(webview_key), webview_generation_(webview_generation), bridge_enabled_(bridge_enabled), window_drag_regions_(window_drag_regions) {}

    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override {
        return this;
    }

    CefRefPtr<CefRequestHandler> GetRequestHandler() override {
        return this;
    }

    CefRefPtr<CefLoadHandler> GetLoadHandler() override {
        return this;
    }

    CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
    void OnTitleChange(CefRefPtr<CefBrowser>, const CefString&) override;
    void OnAddressChange(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, const CefString&) override;
    void OnLoadingStateChange(CefRefPtr<CefBrowser>, bool, bool, bool) override;
    bool HasCommittedPage() const { return !reported_url_.empty(); }

    CefRefPtr<CefFocusHandler> GetFocusHandler() override {
        return this;
    }

    CefRefPtr<CefPermissionHandler> GetPermissionHandler() override { return this; }
    CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return this; }
    bool OnRequestMediaAccessPermission(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, const CefString&, uint32_t, CefRefPtr<CefMediaAccessCallback>) override;
    bool OnShowPermissionPrompt(CefRefPtr<CefBrowser>, uint64_t, const CefString&, uint32_t, CefRefPtr<CefPermissionPromptCallback>) override;
    void OnDismissPermissionPrompt(CefRefPtr<CefBrowser>, uint64_t, cef_permission_request_result_t) override;
    void OnLoadStart(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, TransitionType) override;
    bool CanDownload(CefRefPtr<CefBrowser>, const CefString&, const CefString&) override;
    bool OnBeforeDownload(CefRefPtr<CefBrowser>, CefRefPtr<CefDownloadItem>, const CefString&, CefRefPtr<CefBeforeDownloadCallback>) override;
    void OnDownloadUpdated(CefRefPtr<CefBrowser>, CefRefPtr<CefDownloadItem>, CefRefPtr<CefDownloadItemCallback>) override;
    void CancelPageRequests();
    CefRefPtr<CefDragHandler> GetDragHandler() override { return this; }
    void OnDraggableRegionsChanged(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, const std::vector<CefDraggableRegion>& regions) override;
    bool HandleWindowDragPress(CefRefPtr<CefBrowser> browser, NSEvent *event);
    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override;
    void OnBeforeClose(CefRefPtr<CefBrowser> browser) override;
    void OnGotFocus(CefRefPtr<CefBrowser> browser) override;
    void OnLoadError(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, ErrorCode errorCode, const CefString& errorText, const CefString& failedUrl) override;
    void OnRenderProcessTerminated(CefRefPtr<CefBrowser> browser, TerminationStatus status, int error_code, const CefString& error_string) override;
    bool OnBeforeBrowse(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, CefRefPtr<CefRequest> request, bool user_gesture, bool is_redirect) override;
    bool OnBeforePopup(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int popup_id, const CefString& target_url, const CefString& target_frame_name, WindowOpenDisposition target_disposition, bool user_gesture, const CefPopupFeatures& popupFeatures, CefWindowInfo& windowInfo, CefRefPtr<CefClient>& client, CefBrowserSettings& settings, CefRefPtr<CefDictionaryValue>& extra_info, bool* no_javascript_access) override;
    bool OnProcessMessageReceived(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, CefProcessId source_process, CefRefPtr<CefProcessMessage> message) override;
    std::string WebViewLabel() const {
        if (webview_key_.empty()) return "main";
        size_t separator = webview_key_.find(':');
        return separator == std::string::npos ? webview_key_ : webview_key_.substr(separator + 1);
    }

private:
    void RequestPermission(CefRefPtr<CefBrowser> browser, NSNumber *promptId, const CefString& origin, uint32_t types, void (^reply)(cef_permission_request_result_t));
    void CancelPermissions();
    NSMutableSet<NativeSdkCefPermission *> *prompts_ = [NSMutableSet set];
    std::map<uint32_t, CefRefPtr<CefDownloadItemCallback>> pending_downloads_;
    NativeSdkChromiumHost *host_;
    void ReportNavigation(CefRefPtr<CefBrowser> browser);
    bool loading_ = false;
    bool provisional_ = false;
    std::string reported_url_;
    std::string title_;
    std::string failed_url_;
    int load_error_ = 0;
    int browser_id_ = -1;
    uint64_t window_id_;
    std::string webview_key_;
    uint64_t webview_generation_ = 0;
    bool bridge_enabled_ = true;
    bool window_drag_regions_ = false;
    std::vector<CefDraggableRegion> window_drag_regions_cache_;
    IMPLEMENT_REFCOUNTING(NativeSdkCefClient);
};

// Keep the script in the host source so edits invalidate cached Zig builds.
// Reject manifest denials before Chromium probes CoreAudio. The browser
// still checks every grant. Alloy can grant location without a working
// provider, so give one-shot location queries a finite default timeout.
static const char kNativeSdkCefPageLimits[] = R"PageLimits(
(function(cameraDenied, microphoneDenied) {
    const devices = navigator.mediaDevices;
    if (devices && (cameraDenied || microphoneDenied)) {
        const capture = devices.getUserMedia;
        devices.getUserMedia = function(constraints) {
            if (constraints && ((cameraDenied && constraints.video) || (microphoneDenied && constraints.audio))) {
                return Promise.reject(new DOMException('Permission denied', 'NotAllowedError'));
            }
            return capture.apply(this, arguments);
        };
    }
    const location = navigator.geolocation;
    if (location) {
        const get = location.getCurrentPosition;
        location.getCurrentPosition = function(success, error, options) {
            if (options && options.timeout !== undefined) return get.apply(this, arguments);
            return get.call(this, success, error, {
                timeout: 10000,
                maximumAge: options?.maximumAge,
                enableHighAccuracy: options?.enableHighAccuracy
            });
        };
    }
})
)PageLimits";

class NativeSdkCefApp final : public CefApp, public CefBrowserProcessHandler, public CefRenderProcessHandler {
public:
    explicit NativeSdkCefApp(NSString *executablePath = nil) : executable_path_(executablePath) {}

    CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override {
        return this;
    }

    void OnBeforeChildProcessLaunch(CefRefPtr<CefCommandLine> command_line) override {
        // In a bundle, Chromium rewrites specialized children to sibling
        // helpers such as "<exe> (Renderer)". Only undo that rewrite because
        // --renderer-cmd-prefix may have put a wrapper in argv[0].
        const std::string program = command_line->GetProgram().ToString();
        NSString *programName = NativeSdkStringFromBytes(program.data(), program.size()).lastPathComponent;
        NSString *helperPrefix = [executable_path_.lastPathComponent stringByAppendingString:@" ("];
        if (executable_path_.length > 0 && programName.length > helperPrefix.length + 1 &&
            [programName hasPrefix:helperPrefix] && [programName hasSuffix:@")"]) {
            command_line->SetProgram(executable_path_.UTF8String);
        }
        // Ordinary launches can also have Chromium-looking arguments, so
        // identify the children at their source.
        command_line->AppendSwitch(kCefChildArgument + 2);
    }

    void OnBeforeCommandLineProcessing(const CefString& process_type, CefRefPtr<CefCommandLine> command_line) override {
        // This switch otherwise bypasses OnRequestMediaAccessPermission.
        command_line->RemoveSwitch("enable-media-stream");
        command_line->AppendSwitchWithValue("password-store", "basic");
        command_line->AppendSwitch("use-mock-keychain");
        if (process_type.empty()) {
            NSString *updater = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Contents/Helpers/native-update"];
            if ([NSFileManager.defaultManager isExecutableFileAtPath:updater]) {
                // The SDK replaces this bundle after exit. Chromium's clone
                // serves in-place updates and launches our executable again
                // at shutdown, racing Launch Services when it opens v2.
                std::string disabled = command_line->GetSwitchValue("disable-features").ToString();
                if (!disabled.empty()) disabled += ",";
                disabled += "MacAppCodeSignClone";
                command_line->RemoveSwitch("disable-features");
                command_line->AppendSwitchWithValue("disable-features", disabled);
            }
        }
    }

    CefRefPtr<CefRenderProcessHandler> GetRenderProcessHandler() override {
        return this;
    }

    void OnBrowserCreated(CefRefPtr<CefBrowser> browser, CefRefPtr<CefDictionaryValue> extra_info) override {
        if (!browser) return;
        renderer_policies_.created(browser, {
            extra_info && extra_info->GetBool(kBridgeEnabledExtraInfo),
            extra_info && extra_info->GetBool("native-sdk-window-drag"),
            extra_info && extra_info->HasKey("native-sdk-denied-media") ? extra_info->GetInt("native-sdk-denied-media") : 3,
        });
    }

    void OnBrowserDestroyed(CefRefPtr<CefBrowser> browser) override {
        if (browser) renderer_policies_.destroyed(browser);
    }

    void OnContextCreated(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, CefRefPtr<CefV8Context> context) override {
        if (!browser || !frame) return;
        const auto policy = frame->IsMain() ? renderer_policies_.lookup(browser) : NativeSdkCefPolicy::RendererPolicy{};
        const int denied = policy.denied_media;
        frame->ExecuteJavaScript(std::string(kNativeSdkCefPageLimits) + "(" + (denied & 1 ? "true" : "false") +
                                 "," + (denied & 2 ? "true" : "false") + ");", frame->GetURL(), 0);
        if (policy.window_drag) {
            frame->ExecuteJavaScript(std::string(NATIVE_SDK_WINDOW_DRAG_SOURCE) + "(true);", frame->GetURL(), 0);
        }
        if (!policy.bridge) return;
        CefRefPtr<CefV8Value> bridge = CefV8Value::CreateObject(nullptr, nullptr);
        bridge->SetValue("postMessage", CefV8Value::CreateFunction("postMessage", new NativeSdkCefBridgeV8Handler()), V8_PROPERTY_ATTRIBUTE_READONLY);
        context->GetGlobal()->SetValue("nativeSdkCefBridge", bridge, V8_PROPERTY_ATTRIBUTE_READONLY);
        frame->ExecuteJavaScript(CefString(NativeSdkCefBridgeScript()), frame->GetURL(), 0);
    }

private:
    NSString *const executable_path_;
    NativeSdkCefPolicy::RendererPolicies<CefRefPtr<CefBrowser>> renderer_policies_;
    IMPLEMENT_REFCOUNTING(NativeSdkCefApp);
};

static CefRefPtr<CefDictionaryValue> NativeSdkCefExtraInfo(bool bridge_enabled, bool window_drag_regions, int denied_media) {
    CefRefPtr<CefDictionaryValue> extra_info = CefDictionaryValue::Create();
    extra_info->SetInt("native-sdk-denied-media", denied_media);
    extra_info->SetBool(kBridgeEnabledExtraInfo, bridge_enabled);
    extra_info->SetBool("native-sdk-window-drag", window_drag_regions);
    return extra_info;
}

static bool g_cef_initialized = false;
static bool g_cef_shutdown = false;
/* The CEF root cache path the app resolved at startup
 * (native_sdk_appkit_set_web_profile, called before the host is created,
 * since creating it initializes CEF): by default the app's own data
 * directory's CEF folder, or an override root's webview folder. Empty
 * leaves CEF its default. */
static NSString *g_cef_profile_root = nil;
static CefScopedLibraryLoader g_cef_library_loader;
static bool g_cef_library_loaded = false;

static void shutdownCefIfNeeded() {
    if (!g_cef_initialized || g_cef_shutdown) return;
    CefShutdown();
    g_cef_initialized = false;
    g_cef_shutdown = true;
}

static bool loadCefLibrary() {
    if (g_cef_library_loaded) return true;
    // The main executable and the children launched via browser_subprocess_path
    // have the same location relative to the framework.
    if (!g_cef_library_loader.LoadInMain()) {
        fprintf(stderr, "failed to load Chromium Embedded Framework\n");
        return false;
    }
    g_cef_library_loaded = true;
    return true;
}

static void ensureCefInitialized() {
    if (g_cef_initialized) return;
    g_cef_shutdown = false;
    if (!loadCefLibrary()) return;
    CefMainArgs args(*_NSGetArgc(), *_NSGetArgv());
    NSString *executablePath = [NSBundle mainBundle].executablePath ?: [[[NSProcessInfo processInfo] arguments] firstObject];
    CefRefPtr<NativeSdkCefApp> app = new NativeSdkCefApp(executablePath);
    // Embedders can create the platform directly, without the app runner.
    const int exit_code = CefExecuteProcess(args, app, nullptr);
    if (exit_code >= 0) exit(exit_code);

    CefSettings settings;
    settings.no_sandbox = true;
    settings.multi_threaded_message_loop = false;
    NSString *frameworkPath = NativeSdkCefFrameworkPath();
    NSString *resourcesPath = [frameworkPath stringByAppendingPathComponent:@"Resources"];
    /* One profile per app (and per data-directory override root): CEF's
     * root cache holds cookies, storage and caches, and a root shared by
     * every app (the former Application Support/native-sdk/CEF) let one
     * app read another's data. */
    NSString *cefDataRoot = g_cef_profile_root;
    CefString(&settings.framework_dir_path).FromString(frameworkPath.UTF8String);
    CefString(&settings.resources_dir_path).FromString(resourcesPath.UTF8String);
    if (cefDataRoot.length > 0) {
        NSString *cefCachePath = [cefDataRoot stringByAppendingPathComponent:@"Default"];
        [[NSFileManager defaultManager] createDirectoryAtPath:cefCachePath withIntermediateDirectories:YES attributes:nil error:nil];
        CefString(&settings.root_cache_path).FromString(cefDataRoot.UTF8String);
        CefString(&settings.cache_path).FromString(cefCachePath.UTF8String);
    }
    if (executablePath.length > 0) {
        CefString(&settings.browser_subprocess_path).FromString(executablePath.UTF8String);
    }
    if (!CefInitialize(args, settings, app, nullptr)) {
        fprintf(stderr, "failed to initialize Chromium Embedded Framework\n");
        return;
    }
    g_cef_initialized = true;
}

static NSString *temporaryHtmlUrl(NSString *html) {
    NSString *filename = [NSString stringWithFormat:@"native-sdk-cef-%@.html", [[NSUUID UUID] UUIDString]];
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:filename];
    NSError *error = nil;
    if (![html writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&error]) {
        NSLog(@"native-sdk: failed to write temporary CEF HTML file: %@", error);
        return @"about:blank";
    }
    return [NSURL fileURLWithPath:path].absoluteString;
}

static NSString *NativeSdkResolvedAssetRoot(NSString *rootPath) {
    if (rootPath.length == 0 || [rootPath isEqualToString:@"."]) {
        return [NSBundle mainBundle].resourcePath ?: [[NSFileManager defaultManager] currentDirectoryPath];
    }
    if (rootPath.isAbsolutePath) return rootPath;
    NSString *resourcePath = [NSBundle mainBundle].resourcePath;
    if (resourcePath.length > 0) {
        return [resourcePath stringByAppendingPathComponent:rootPath];
    }
    return [[[NSFileManager defaultManager] currentDirectoryPath] stringByAppendingPathComponent:rootPath];
}

static NSURL *NativeSdkAssetEntryFileURL(NSString *rootPath, NSString *entryPath) {
    NSString *entry = entryPath.length > 0 ? entryPath : @"index.html";
    while ([entry hasPrefix:@"/"]) {
        entry = [entry substringFromIndex:1];
    }
    return [NSURL fileURLWithPath:[NativeSdkResolvedAssetRoot(rootPath ?: @"") stringByAppendingPathComponent:entry]];
}

static BOOL NativeSdkPathHasUnsafeSegment(NSString *path) {
    for (NSString *segment in [path componentsSeparatedByString:@"/"]) {
        if (segment.length == 0) continue;
        if ([segment isEqualToString:@"."] || [segment isEqualToString:@".."]) return YES;
        if ([segment containsString:@"\\"]) return YES;
    }
    return NO;
}

static NSString *NativeSdkSafeAssetPath(NSURL *url, NSString *entryPath) {
    if (!url) return nil;
    NSString *path = url.path.stringByRemovingPercentEncoding ?: url.path;
    if (path.length == 0 || [path isEqualToString:@"/"]) return entryPath.length > 0 ? entryPath : @"index.html";
    while ([path hasPrefix:@"/"]) {
        path = [path substringFromIndex:1];
    }
    if (path.length == 0) return entryPath.length > 0 ? entryPath : @"index.html";
    if (NativeSdkPathHasUnsafeSegment(path)) return nil;
    return path;
}

static NSString *NativeSdkAbsolutePath(NSString *path) {
    if (path.length == 0) return [[NSFileManager defaultManager] currentDirectoryPath];
    if (path.isAbsolutePath) return path;
    return [[[NSFileManager defaultManager] currentDirectoryPath] stringByAppendingPathComponent:path];
}

static NSString *NativeSdkExistingPath(NSString *path) {
    if (path.length == 0) return nil;
    return [[NSFileManager defaultManager] fileExistsAtPath:path] ? path : nil;
}

static NSString *NativeSdkCefFrameworkPath(void) {
    NSBundle *bundle = [NSBundle mainBundle];
    NSString *bundleFramework = [[bundle privateFrameworksPath] stringByAppendingPathComponent:@"Chromium Embedded Framework.framework"];
    if (NativeSdkExistingPath(bundleFramework)) return bundleFramework;

    NSString *bundleContentsFramework = [[bundle.bundlePath stringByAppendingPathComponent:@"Contents/Frameworks"] stringByAppendingPathComponent:@"Chromium Embedded Framework.framework"];
    if (NativeSdkExistingPath(bundleContentsFramework)) return bundleContentsFramework;

    NSString *devRoot = NativeSdkAbsolutePath(@NATIVE_SDK_CEF_DIR);
    return [devRoot stringByAppendingPathComponent:@"Release/Chromium Embedded Framework.framework"];
}

static NSScreen *NativeSdkPrimaryScreen(void) {
    return [NSScreen screens].firstObject ?: [NSScreen mainScreen];
}

static NSScreen *NativeSdkScreenForFrame(NSRect frame) {
    NSArray<NSScreen *> *screens = [NSScreen screens];
    NSScreen *bestScreen = nil;
    CGFloat bestArea = 0;
    for (NSScreen *screen in screens) {
        NSRect intersection = NSIntersectionRect(frame, screen.visibleFrame);
        CGFloat area = NSWidth(intersection) * NSHeight(intersection);
        if (area > bestArea) {
            bestArea = area;
            bestScreen = screen;
        }
    }
    if (bestScreen) return bestScreen;

    NSPoint center = NSMakePoint(NSMidX(frame), NSMidY(frame));
    CGFloat bestDistance = CGFLOAT_MAX;
    for (NSScreen *screen in screens) {
        NSRect visible = screen.visibleFrame;
        CGFloat nearestX = MIN(MAX(center.x, NSMinX(visible)), NSMaxX(visible));
        CGFloat nearestY = MIN(MAX(center.y, NSMinY(visible)), NSMaxY(visible));
        CGFloat dx = center.x - nearestX;
        CGFloat dy = center.y - nearestY;
        CGFloat distance = dx * dx + dy * dy;
        if (distance < bestDistance) {
            bestDistance = distance;
            bestScreen = screen;
        }
    }
    return bestScreen ?: [NSScreen mainScreen];
}

static NSRect NativeSdkConstrainFrameToScreen(NSRect frame, NSScreen *screen) {
    if (!screen) return frame;
    NSRect visible = screen.visibleFrame;
    if (frame.size.width > visible.size.width) frame.size.width = visible.size.width;
    if (frame.size.height > visible.size.height) frame.size.height = visible.size.height;
    if (NSMinX(frame) < NSMinX(visible)) frame.origin.x = NSMinX(visible);
    if (NSMinY(frame) < NSMinY(visible)) frame.origin.y = NSMinY(visible);
    if (NSMaxX(frame) > NSMaxX(visible)) frame.origin.x = NSMaxX(visible) - frame.size.width;
    if (NSMaxY(frame) > NSMaxY(visible)) frame.origin.y = NSMaxY(visible) - frame.size.height;
    return frame;
}

static NSRect NativeSdkConstrainFrame(NSRect frame) {
    return NativeSdkConstrainFrameToScreen(frame, NativeSdkScreenForFrame(frame));
}

static NSRect NativeSdkCenterFrameOnScreen(NSRect frame, NSScreen *screen) {
    frame = NativeSdkConstrainFrameToScreen(frame, screen);
    if (!screen) return frame;
    NSRect visible = screen.visibleFrame;
    frame.origin.x = NSMidX(visible) - NSWidth(frame) / 2.0;
    frame.origin.y = NSMidY(visible) - NSHeight(frame) / 2.0;
    return NativeSdkConstrainFrameToScreen(frame, screen);
}

static const char *NativeSdkCefBridgeScript() {
    return "(function(){"
        "if(window.zero&&window.zero.invoke){return;}"
        "var pending=new Map();"
        "var listeners=new Map();"
        "var pageId=Array.from(crypto.getRandomValues(new Uint32Array(4)),function(n){return n.toString(16).padStart(8,'0');}).join('');var nextId=1;"
        "function post(message){"
        "if(window.webkit&&window.webkit.messageHandlers&&window.webkit.messageHandlers.nativeSdkBridge){window.webkit.messageHandlers.nativeSdkBridge.postMessage(message);return;}"
        "if(window.nativeSdkCefBridge&&window.nativeSdkCefBridge.postMessage){window.nativeSdkCefBridge.postMessage(message);return;}"
        "throw new Error('native-sdk bridge transport is unavailable');"
        "}"
        "function complete(response){"
        "var id=response&&response.id!=null?String(response.id):'';"
        "var entry=pending.get(id);"
        "if(!entry){return;}"
        "pending.delete(id);"
        "if(response.ok){entry.resolve(response.result===undefined?null:response.result);return;}"
        "var errorInfo=response.error||{};"
        "var error=new Error(errorInfo.message||'Native command failed');"
        "error.code=errorInfo.code||'internal_error';"
        "entry.reject(error);"
        "}"
        "function invoke(command,payload){"
        "if(typeof command!=='string'||command.length===0){return Promise.reject(new TypeError('command must be a non-empty string'));}"
        "var id=pageId+':'+nextId++;"
        "var envelope=JSON.stringify({id:id,command:command,payload:payload===undefined?null:payload});"
        "return new Promise(function(resolve,reject){"
        "pending.set(id,{resolve:resolve,reject:reject});"
        "try{post(envelope);}catch(error){pending.delete(id);reject(error);}"
        "});"
        "}"
        "function selector(value){if(value===undefined)return {};return typeof value==='number'?{id:value}:{label:String(value)};}"
        "function ensureString(value,name){if(typeof value!=='string'||value.length===0){throw new TypeError(name+' must be a non-empty string');}return value;}"
        "function ensureText(value,name){if(typeof value!=='string'){throw new TypeError(name+' must be a string');}return value;}"
        "function ensureNumber(value,name){if(typeof value!=='number'||!isFinite(value)){throw new TypeError(name+' must be a finite number');}return value;}"
        "function commandPayload(value){if(typeof value==='string'){return {name:ensureString(value,'command')};}value=value||{};var name=value.name!=null?value.name:value.id;return {name:ensureString(name,'command')};}"
        "function validateWebViewSelector(options){if(options.label!=null){ensureString(options.label,'label');}if(options.windowId!=null&&(typeof options.windowId!=='number'||!isFinite(options.windowId)||options.windowId<0||Math.floor(options.windowId)!==options.windowId)){throw new TypeError('windowId must be a non-negative integer');}}"
        "function framePayload(options){options=options||{};validateWebViewSelector(options);var frame=options.frame||options;return {label:options.label,windowId:options.windowId,url:options.url,frame:{x:frame.x==null?0:ensureNumber(frame.x,'frame.x'),y:frame.y==null?0:ensureNumber(frame.y,'frame.y'),width:ensureNumber(frame.width,'frame.width'),height:ensureNumber(frame.height,'frame.height')}};}"
        "function createPayload(options){options=options||{};ensureString(options.url,'url');var payload=framePayload(options);if(options.layer!=null){payload.layer=ensureNumber(options.layer,'layer');}if(options.transparent!=null){payload.transparent=!!options.transparent;}if(options.bridge!=null){payload.bridge=!!options.bridge;}if(options.visible!=null){payload.visible=!!options.visible;}return payload;}"
        "function navigatePayload(options){options=options||{};validateWebViewSelector(options);ensureString(options.url,'url');return {label:options.label,windowId:options.windowId,url:options.url};}"
        "function closePayload(options){options=options||{};validateWebViewSelector(options);return {label:options.label,windowId:options.windowId};}"
        "function webviewHandle(info){return Object.freeze(Object.assign({},info,{setFrame:function(frame){return webviews.setFrame({label:info.label,windowId:info.windowId,frame:frame});},navigate:function(url){return webviews.navigate({label:info.label,windowId:info.windowId,url:url});},setZoom:function(zoom){return webviews.setZoom({label:info.label,windowId:info.windowId,zoom:zoom});},setLayer:function(layer){return webviews.setLayer({label:info.label,windowId:info.windowId,layer:layer});},close:function(){return webviews.close({label:info.label,windowId:info.windowId});}}));}"
        "function validateViewSelector(options){options=options||{};ensureString(options.label,'label');if(options.windowId!=null&&(typeof options.windowId!=='number'||!isFinite(options.windowId)||options.windowId<0||Math.floor(options.windowId)!==options.windowId)){throw new TypeError('windowId must be a non-negative integer');}}"
        "function viewSelectorPayload(options){if(typeof options==='string'){return {label:ensureString(options,'label')};}options=options||{};validateViewSelector(options);return {label:options.label,windowId:options.windowId};}"
        "function optionalFramePayload(options){var frame=options.frame||((options.x!=null||options.y!=null||options.width!=null||options.height!=null)?options:null);if(!frame){return null;}return {x:frame.x==null?0:ensureNumber(frame.x,'frame.x'),y:frame.y==null?0:ensureNumber(frame.y,'frame.y'),width:ensureNumber(frame.width,'frame.width'),height:ensureNumber(frame.height,'frame.height')};}"
        "function viewCreatePayload(options){options=options||{};validateViewSelector(options);ensureString(options.kind,'kind');var payload={label:options.label,kind:options.kind,windowId:options.windowId};var frame=optionalFramePayload(options);if(frame){payload.frame=frame;}if(options.parent!=null){payload.parent=ensureString(options.parent,'parent');}if(options.role!=null){payload.role=ensureText(options.role,'role');}if(options.accessibilityLabel!=null){payload.accessibilityLabel=ensureText(options.accessibilityLabel,'accessibilityLabel');}if(options.text!=null){payload.text=ensureText(options.text,'text');}if(options.command!=null){payload.command=ensureText(options.command,'command');}if(options.url!=null){payload.url=ensureString(options.url,'url');}if(options.layer!=null){payload.layer=ensureNumber(options.layer,'layer');}if(options.visible!=null){payload.visible=!!options.visible;}if(options.enabled!=null){payload.enabled=!!options.enabled;}if(options.transparent!=null){payload.transparent=!!options.transparent;}if(options.bridge!=null){payload.bridge=!!options.bridge;}return payload;}"
        "function viewPatchPayload(options){options=options||{};validateViewSelector(options);var payload={label:options.label,windowId:options.windowId};var frame=optionalFramePayload(options);if(frame){payload.frame=frame;}if(options.layer!=null){payload.layer=ensureNumber(options.layer,'layer');}if(options.visible!=null){payload.visible=!!options.visible;}if(options.enabled!=null){payload.enabled=!!options.enabled;}if(options.role!=null){payload.role=ensureText(options.role,'role');}if(options.accessibilityLabel!=null){payload.accessibilityLabel=ensureText(options.accessibilityLabel,'accessibilityLabel');}if(options.text!=null){payload.text=ensureText(options.text,'text');}if(options.command!=null){payload.command=ensureText(options.command,'command');}if(options.url!=null){payload.url=ensureString(options.url,'url');}return payload;}"
        "function viewFramePayload(options){options=options||{};validateViewSelector(options);var frame=options.frame||options;return {label:options.label,windowId:options.windowId,frame:{x:frame.x==null?0:ensureNumber(frame.x,'frame.x'),y:frame.y==null?0:ensureNumber(frame.y,'frame.y'),width:ensureNumber(frame.width,'frame.width'),height:ensureNumber(frame.height,'frame.height')}};}"
        "function viewVisiblePayload(options){options=options||{};validateViewSelector(options);if(options.visible==null){throw new TypeError('visible is required');}return {label:options.label,windowId:options.windowId,visible:!!options.visible};}"
        "function viewHandle(info){return Object.freeze(Object.assign({},info,{update:function(patch){return views.update(Object.assign({},patch||{},{label:info.label,windowId:info.windowId}));},setFrame:function(frame){return views.setFrame({label:info.label,windowId:info.windowId,frame:frame});},setVisible:function(visible){return views.setVisible({label:info.label,windowId:info.windowId,visible:visible});},focus:function(){return views.focus({label:info.label,windowId:info.windowId});},close:function(){return views.close({label:info.label,windowId:info.windowId});}}));}"
        "function on(name,callback){if(typeof callback!=='function'){throw new TypeError('callback must be a function');}var set=listeners.get(name);if(!set){set=new Set();listeners.set(name,set);}set.add(callback);return function(){off(name,callback);};}"
        "function off(name,callback){var set=listeners.get(name);if(set){set.delete(callback);if(set.size===0){listeners.delete(name);}}}"
        "function emit(name,detail){var set=listeners.get(name);if(set){Array.from(set).forEach(function(callback){callback(detail);});}window.dispatchEvent(new CustomEvent('native-sdk:'+name,{detail:detail}));}"
        "var commands=Object.freeze({"
        "invoke:function(value){return invoke('native-sdk.command.invoke',commandPayload(value));},"
        "list:function(){return invoke('native-sdk.command.list',{});}"
        "});"
        "var windows=Object.freeze({"
        "create:function(options){return invoke('native-sdk.window.create',options||{});},"
        "list:function(){return invoke('native-sdk.window.list',{});},"
        "focus:function(value){return invoke('native-sdk.window.focus',selector(value));},"
        "minimize:function(value){return invoke('native-sdk.window.minimize',selector(value));},"
        "maximize:function(value){return invoke('native-sdk.window.maximize',selector(value));},"
        "unmaximize:function(value){return invoke('native-sdk.window.unmaximize',selector(value));},"
        "requestClose:function(value){return invoke('native-sdk.window.requestClose',selector(value));},"
        "close:function(value){return invoke('native-sdk.window.close',selector(value));}"
        "});"
        "function parseUpdateStatus(text){"
        "var status={downgrade:false};"
        "text.split('\\n').forEach(function(line){"
        "if(line==='downgrade'){status.downgrade=true;return;}"
        "if(line.indexOf('last updated ')===0){status.lastUpdated=line.slice(13);return;}"
        "if(line.indexOf('install failed ')===0){status.installFailed=line.slice(15);return;}"
        "var i=line.indexOf(' '),key=line.slice(0,i),value=line.slice(i+1);"
        "switch(key){case 'size':case 'received':case 'percent':status[key]=Number(value);break;"
        "case 'state':case 'installed':case 'channel':case 'version':case 'reason':case 'error':case 'authorization':status[key]=value;break;}"
        "});return status;}"
        "var updates=Object.freeze({"
        "status:function(){return invoke('native-sdk.updates.status',{}).then(parseUpdateStatus);},"
        "check:function(){return invoke('native-sdk.updates.check',{});},"
        "download:function(){return invoke('native-sdk.updates.download',{});},"
        "cancel:function(){return invoke('native-sdk.updates.cancel',{});},"
        "discard:function(){return invoke('native-sdk.updates.discard',{});},"
        "notes:function(){return invoke('native-sdk.updates.notes',{});},"
        "restart:function(){return invoke('native-sdk.updates.restart',{});},"
        "setChannel:function(name){return invoke('native-sdk.updates.channel',{channel:ensureString(name,'channel')});},"
        "onStatus:function(callback){if(typeof callback!=='function')throw new TypeError('callback must be a function');return on('updates:status',function(text){callback(parseUpdateStatus(text));});}"
        "});"
        "var dialogs=Object.freeze({"
        "openFile:function(options){return invoke('native-sdk.dialog.openFile',options||{});},"
        "saveFile:function(options){return invoke('native-sdk.dialog.saveFile',options||{});},"
        "showMessage:function(options){return invoke('native-sdk.dialog.showMessage',options||{});}"
        "});"
        "function clipboardReadPayload(value){value=value||{};return {mimeType:ensureString(value.mimeType||value.type||'text/plain','mimeType')};}"
        "function clipboardWritePayload(value){if(typeof value==='string'){return {mimeType:'text/plain',data:value};}value=value||{};var data=value.data!=null?value.data:(value.text!=null?value.text:value.value);return {mimeType:ensureString(value.mimeType||value.type||'text/plain','mimeType'),data:ensureText(data,'data')};}"
        "var clipboard=Object.freeze({"
        "readText:function(){return invoke('native-sdk.clipboard.readText',{});},"
        "writeText:function(value){var text=typeof value==='string'?value:(value||{}).text;return invoke('native-sdk.clipboard.writeText',{text:ensureText(text,'text')});},"
        "read:function(value){return invoke('native-sdk.clipboard.read',clipboardReadPayload(value));},"
        "write:function(value){return invoke('native-sdk.clipboard.write',clipboardWritePayload(value));}"
        "});"
        "var os=Object.freeze({"
        "openUrl:function(value){var options=typeof value==='string'?{url:value}:(value||{});return invoke('native-sdk.os.openUrl',{url:ensureString(options.url,'url')});},"
        "showNotification:function(value){var options=typeof value==='string'?{title:value}:(value||{});var payload={title:ensureString(options.title,'title')};if(options.id!=null){payload.id=ensureString(options.id,'id');}if(options.subtitle!=null){payload.subtitle=ensureString(options.subtitle,'subtitle');}if(options.body!=null){payload.body=ensureString(options.body,'body');}if(options.actionLabel!=null){payload.actionLabel=ensureString(options.actionLabel,'actionLabel');}if(options.actionCommand!=null){payload.actionCommand=ensureString(options.actionCommand,'actionCommand');}if(options.activationCommand!=null){payload.activationCommand=ensureString(options.activationCommand,'activationCommand');}return invoke('native-sdk.os.showNotification',payload);},"
        "revealPath:function(value){var options=typeof value==='string'?{path:value}:(value||{});return invoke('native-sdk.os.revealPath',{path:ensureString(options.path,'path')});},"
        "addRecentDocument:function(value){var options=typeof value==='string'?{path:value}:(value||{});return invoke('native-sdk.os.addRecentDocument',{path:ensureString(options.path,'path')});},"
        "clearRecentDocuments:function(){return invoke('native-sdk.os.clearRecentDocuments',{});}"
        "});"
        "function credentialPayload(value){value=value||{};return {service:ensureString(value.service,'service'),account:ensureString(value.account,'account')};}"
        "function credentialSetPayload(value){var payload=credentialPayload(value);payload.secret=ensureString(value.secret!=null?value.secret:value.value,'secret');return payload;}"
        "var credentials=Object.freeze({"
        "set:function(value){return invoke('native-sdk.credentials.set',credentialSetPayload(value));},"
        "get:function(value){return invoke('native-sdk.credentials.get',credentialPayload(value));},"
        "delete:function(value){return invoke('native-sdk.credentials.delete',credentialPayload(value));}"
        "});"
        "function platformFeaturePayload(value){if(typeof value==='string'){return {feature:ensureString(value,'feature')};}value=value||{};return {feature:ensureString(value.feature!=null?value.feature:value.name,'feature')};}"
        "var platform=Object.freeze({"
        "supports:function(value){return invoke('native-sdk.platform.supports',platformFeaturePayload(value));},"
        "webEngine:function(){return invoke('native-sdk.platform.webEngine',{});}"
        "});"
        "function zoomPayload(options){options=options||{};validateWebViewSelector(options);return {label:options.label,windowId:options.windowId,zoom:ensureNumber(options.zoom,'zoom')};}"
        "function layerPayload(options){options=options||{};validateWebViewSelector(options);return {label:options.label,windowId:options.windowId,layer:ensureNumber(options.layer,'layer')};}"
        "var webviews=Object.freeze({"
        "create:function(options){return invoke('native-sdk.webview.create',createPayload(options)).then(webviewHandle);},"
        "list:function(){return invoke('native-sdk.webview.list',{});},"
        "setFrame:function(options){return invoke('native-sdk.webview.setFrame',framePayload(options));},"
        "navigate:function(options){return invoke('native-sdk.webview.navigate',navigatePayload(options));},"
        "goBack:function(options){return invoke('native-sdk.webview.goBack',closePayload(options));},"
        "goForward:function(options){return invoke('native-sdk.webview.goForward',closePayload(options));},"
        "reload:function(options){return invoke('native-sdk.webview.reload',closePayload(options));},"
        "stop:function(options){return invoke('native-sdk.webview.stop',closePayload(options));},"
        "setZoom:function(options){return invoke('native-sdk.webview.setZoom',zoomPayload(options));},"
        "setLayer:function(options){return invoke('native-sdk.webview.setLayer',layerPayload(options));},"
        "close:function(options){return invoke('native-sdk.webview.close',closePayload(options));}"
        "});"
        "var views=Object.freeze({"
        "create:function(options){return invoke('native-sdk.view.create',viewCreatePayload(options)).then(viewHandle);},"
        "list:function(){return invoke('native-sdk.view.list',{});},"
        "update:function(options,patch){if(typeof options==='string'){return invoke('native-sdk.view.update',viewPatchPayload(Object.assign({},patch||{},{label:options}))).then(viewHandle);}return invoke('native-sdk.view.update',viewPatchPayload(options)).then(viewHandle);},"
        "setFrame:function(options){return invoke('native-sdk.view.setFrame',viewFramePayload(options)).then(viewHandle);},"
        "setVisible:function(options){return invoke('native-sdk.view.setVisible',viewVisiblePayload(options)).then(viewHandle);},"
        "focus:function(options){return invoke('native-sdk.view.focus',viewSelectorPayload(options)).then(viewHandle);},"
        "focusNext:function(options){options=options||{};return invoke('native-sdk.view.focusNext',{windowId:options.windowId}).then(viewHandle);},"
        "focusPrevious:function(options){options=options||{};return invoke('native-sdk.view.focusPrevious',{windowId:options.windowId}).then(viewHandle);},"
        "close:function(options){return invoke('native-sdk.view.close',viewSelectorPayload(options));}"
        "});"
        NATIVE_SDK_LAUNCHES_SOURCE
        "Object.defineProperty(window,'zero',{value:Object.freeze({invoke:invoke,app:app,on:on,off:off,commands:commands,windows:windows,updates:updates,dialogs:dialogs,clipboard:clipboard,os:os,credentials:credentials,platform:platform,webviews:webviews,views:views,_complete:complete,_emit:emit}),configurable:false});"
        "})();";
}

} // namespace

// Called before the runner can claim the data directory or forward argv.
extern "C" void native_sdk_cef_run_child_process(void) {
    const int argc = *_NSGetArgc();
    char **argv = *_NSGetArgv();
    for (int i = 1; i < argc; ++i) {
        if (strcmp(argv[i], "--") == 0) break;
        if (strcmp(argv[i], kCefChildArgument) != 0) continue;
        @autoreleasepool {
            if (!loadCefLibrary()) exit(EXIT_FAILURE);
            const int code = CefExecuteProcess(CefMainArgs(argc, argv), new NativeSdkCefApp(), nullptr);
            if (code >= 0) exit(code);
            return;  // CEF identified the browser process.
        }
    }
}

// Defined at file scope further down, like this declaration: in C++ a
// declaration inside the anonymous namespace names a different function.
static void NativeSdkApplyHiddenInsetTitlebar(NSWindow *window, int titlebar_style, NativeSdkChromiumWindowDelegate *delegate);

@implementation NativeSdkChromiumApplication

- (BOOL)isHandlingSendEvent {
    return self.handlingSendEvent;
}

- (void)setHandlingSendEvent:(BOOL)handlingSendEvent {
    _handlingSendEvent = handlingSendEvent;
}

- (void)sendEvent:(NSEvent *)event {
    CefScopedSendingEvent scopedSendingEvent;
    [super sendEvent:event];
}

@end

@interface NativeSdkChromiumWindowDelegate : NSObject <NSWindowDelegate>
@property(nonatomic, assign) NativeSdkChromiumHost *host;
@property(nonatomic, assign) uint64_t windowId;
/// Set for tall-titlebar windows, whose delegate KVO-observes the
/// window's `contentLayoutRect` (chrome re-query timing) and must
/// unregister before the window closes.
@property(nonatomic, assign) BOOL observesContentLayout;
@end

/// NSApp's delegate (unretained by NSApp; the host keeps the strong
/// ref). It receives system open requests and Dock reopens.
@interface NativeSdkChromiumAppDelegate : NSObject <NSApplicationDelegate>
@property(nonatomic, assign) NativeSdkChromiumHost *host;
@end

@interface NativeSdkChromiumShortcut : NSObject
@property(nonatomic, strong) NSString *identifier;
@property(nonatomic, strong) NSString *key;
@property(nonatomic, assign) uint32_t modifiers;
@end

@interface NativeSdkCefTraySegmentedControl : NSSegmentedControl
@property(nonatomic, assign) NSInteger sourceSelectedSegment;
@end

@interface NativeSdkChromiumStatusItemEntry : NSObject
@property(nonatomic, assign) uint32_t identifier;
@property(nonatomic, strong) NSStatusItem *item;
@property(nonatomic, strong) NSImage *baseImage;
@property(nonatomic, strong) NSMenu *menu;
@property(nonatomic, strong) NSString *presentationTitle;
@property(nonatomic, assign) double presentationWidth;
@property(nonatomic, assign) int presentationTone;
@property(nonatomic, assign) double presentationIconOpacity;
@property(nonatomic, assign) BOOL presentationMonospaced;
@property(nonatomic, assign) double presentationFontSize;
@property(nonatomic, assign) int presentationFontWeight;
@property(nonatomic, strong) NSString *activationCommand;
@property(nonatomic, strong) NSString *alternateActivationCommand;
@property(nonatomic, strong) NSString *openCommand;
@end

/* Captures the selected item id of a context-menu popUp (NSMenuItem
 * targets are weak; the presenter block keeps this alive). */
@interface NativeSdkChromiumContextMenuTarget : NSObject
@property(nonatomic, assign) uint32_t selectedItemId;
- (void)contextMenuItemClicked:(NSMenuItem *)item;
@end

@implementation NativeSdkChromiumContextMenuTarget

- (void)contextMenuItemClicked:(NSMenuItem *)item {
    NSNumber *value = item.representedObject;
    if ([value isKindOfClass:[NSNumber class]]) self.selectedItemId = value.unsignedIntValue;
}

@end

@interface NativeSdkChromiumHost : NSObject <NSMenuDelegate, NativeSdkUpdateHost>
@property(nonatomic, strong) NativeSdkUpdateController *updates;
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) NSView *browserContainer;
@property(nonatomic, strong) NativeSdkChromiumWindowDelegate *delegate;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSWindow *> *windows;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSView *> *browserContainers;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NativeSdkChromiumWindowDelegate *> *delegates;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *bridgeOrigins;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *internalURLPrefixes;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *assetRoots;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *assetEntries;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *assetOrigins;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *windowLabels;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *fallbackURLs;
/// close_policy per window (0 = quit, 1 = hide) and the windows that
/// policy currently hides — mirrors the AppKit host's bookkeeping.
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *windowClosePolicies;
@property(nonatomic, strong) NSMutableSet<NSNumber *> *policyHiddenWindows;
@property(nonatomic, strong) NSMutableSet<NSNumber *> *passiveShowWindows;
@property(nonatomic, strong) id reopenDelegate;
@property(nonatomic, assign) native_sdk_open_urls_callback_t deliverOpenURLs;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSView *> *webviewViews;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *webviewDeclaredURLs;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *webviewPendingURLs;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *webviewPendingZooms;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *webviewGenerations;
@property(nonatomic, strong) NSMutableSet<NSString *> *closingWebViewKeys;
@property(nonatomic, assign) uint64_t nextWebViewGeneration;
@property(nonatomic, strong) NSTimer *timer;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSTimer *> *appTimers;
/* Created with the first notification; it connects to the notification
 * center only then. */
@property(nonatomic, strong) NativeSdkUserNotifications *userNotifications;
@property(nonatomic, strong) NSString *appName;
/* The human-facing app name (app.zon display_name, empty = appName):
 * drives the application menu title and its About/Hide/Quit labels, the
 * process name, and the About panel. */
@property(nonatomic, strong) NSString *displayName;
/* app.zon version and description for the About panel; empty when
 * undeclared. */
@property(nonatomic, strong) NSString *appVersion;
@property(nonatomic, strong) NSString *aboutDescription;
@property(nonatomic, assign) native_sdk_appkit_event_callback_t callback;
@property(nonatomic, assign) native_sdk_appkit_bridge_callback_t bridgeCallback;
@property(nonatomic, assign) void *context;
@property(nonatomic, assign) void *bridgeContext;
@property(nonatomic, assign) BOOL didShutdown;
@property(nonatomic, assign) BOOL cefLoopRunning;
/* A quit verb that arrived before the CEF loop (see
 * native_sdk_appkit_request_stop): parked here, drained at top level
 * by runWithCallback's drainPendingPreRunStop calls once the pre-run
 * dispatch that carried it has returned. */
@property(nonatomic, assign) BOOL pendingPreRunStop;
@property(nonatomic, assign) BOOL stopRequested;
@property(nonatomic, assign) BOOL observesApplicationActivation;
@property(nonatomic, strong) id shortcutEventMonitor;
@property(nonatomic, strong) id windowDragEventMonitor;
@property(nonatomic, strong) NSMutableSet<NSNumber *> *windowDragRegionWindows;
@property(nonatomic, strong) NSArray<NativeSdkChromiumShortcut *> *shortcuts;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NativeSdkChromiumStatusItemEntry *> *statusItems;
@property(nonatomic, assign) native_sdk_appkit_tray_callback_t trayCallback;
@property(nonatomic, assign) void *trayContext;
@property(nonatomic) CefRefPtr<NativeSdkCefClient> cefClient;
@property(nonatomic) CefRefPtr<CefBrowser> browser;
@property(nonatomic, assign) std::map<uint64_t, CefRefPtr<NativeSdkCefClient>> *cefClients;
@property(nonatomic, assign) std::map<uint64_t, CefRefPtr<CefBrowser>> *browsers;
@property(nonatomic, assign) std::map<std::string, CefRefPtr<NativeSdkCefClient>> *webviewCefClients;
@property(nonatomic, assign) std::map<std::string, CefRefPtr<CefBrowser>> *webviewBrowsers;
@property(nonatomic) int downloadPolicy;
@property(nonatomic) NativeSdkCefPolicy::Permissions permissions;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NativeSdkCefDownload *> *downloads;
@property(nonatomic) native_sdk_webview_policies_t webViewPolicies;
@property(nonatomic, strong) NSArray<NSString *> *allowedNavigationOrigins;
@property(nonatomic, strong) NSArray<NSString *> *allowedExternalURLs;
@property(nonatomic, assign) NSInteger externalLinkAction;
- (instancetype)initWithAppName:(NSString *)appName displayName:(NSString *)displayName version:(NSString *)version bundleIdentifier:(NSString *)bundleIdentifier aboutDescription:(NSString *)aboutDescription dockVisible:(BOOL)dockVisible title:(NSString *)title x:(double)x y:(double)y width:(double)width height:(double)height restoreFrame:(BOOL)restoreFrame initialPlacement:(int)initialPlacement restorePolicy:(int)restorePolicy titlebarStyle:(int)titlebarStyle;
- (void)configureApplication;
- (void)buildMenuBar;
- (NSMenuItem *)menuItem:(NSString *)title action:(SEL)action key:(NSString *)key modifiers:(NSEventModifierFlags)modifiers;
- (BOOL)createWindowWithId:(uint64_t)windowId title:(NSString *)title label:(NSString *)label x:(double)x y:(double)y width:(double)width height:(double)height restoreFrame:(BOOL)restoreFrame initialPlacement:(int)initialPlacement restorePolicy:(int)restorePolicy resizable:(BOOL)resizable titlebarStyle:(int)titlebarStyle windowFlags:(uint32_t)windowFlags makeMain:(BOOL)makeMain;
- (void)orderWindowForImplicitShow:(uint64_t)windowId;
- (void)focusWindowWithId:(uint64_t)windowId;
- (void)closeWindowWithId:(uint64_t)windowId;
- (void)hideWindowWithId:(uint64_t)windowId;
- (void)showWindowWithId:(uint64_t)windowId;
- (void)miniaturizeWindowWithId:(uint64_t)windowId;
- (BOOL)reopenPolicyHiddenWindows;
- (void)runWithCallback:(native_sdk_appkit_event_callback_t)callback context:(void *)context;
- (void)stop;
- (BOOL)drainPendingPreRunStop;
- (void)emitEvent:(native_sdk_appkit_event_t)event;
- (void)startAppTimerWithId:(uint64_t)timerId intervalNs:(uint64_t)intervalNs repeats:(BOOL)repeats;
- (void)cancelAppTimerWithId:(uint64_t)timerId;
- (void)invalidateAppTimers;
- (void)wakeFromAnyThread;
- (void)startApplicationActivationObservers;
- (void)stopApplicationActivationObservers;
- (void)applicationDidBecomeActive:(NSNotification *)notification;
- (void)applicationDidResignActive:(NSNotification *)notification;
- (NativeSdkUserNotifications *)ensureUserNotifications;
- (void)emitResize;
- (void)emitResizeForWindowId:(uint64_t)windowId;
- (void)emitWindowFrameForWindowId:(uint64_t)windowId open:(BOOL)open;
- (void)emitFrame;
- (void)emitShutdown;
- (NSString *)webViewKeyForWindow:(uint64_t)windowId label:(NSString *)label;
- (void)emitViewFocusedForWindowId:(uint64_t)windowId label:(NSString *)label;
- (void)loadSource:(NSString *)source kind:(NSInteger)kind assetRoot:(NSString *)assetRoot entry:(NSString *)entry origin:(NSString *)origin spaFallback:(BOOL)spaFallback;
- (void)loadSource:(NSString *)source kind:(NSInteger)kind assetRoot:(NSString *)assetRoot entry:(NSString *)entry origin:(NSString *)origin spaFallback:(BOOL)spaFallback windowId:(uint64_t)windowId;
- (void)setAllowedNavigationOrigins:(NSArray<NSString *> *)origins externalURLs:(NSArray<NSString *> *)externalURLs externalAction:(NSInteger)externalAction;
- (BOOL)isInternalURL:(NSURL *)url;
- (BOOL)isInternalURL:(NSURL *)url windowId:(uint64_t)windowId;
- (BOOL)allowsNavigationURL:(NSURL *)url windowId:(uint64_t)windowId policy:(const native_sdk_webview_policy_t *)policy;
- (BOOL)openExternalURLIfAllowed:(NSURL *)url;
- (void)refuseNewWindowForURL:(NSURL *)url windowId:(uint64_t)windowId policy:(const native_sdk_webview_policy_t *)policy;
- (NSString *)resolvedWebViewURLString:(NSString *)url windowId:(uint64_t)windowId;
- (BOOL)createWebViewInWindow:(uint64_t)windowId label:(NSString *)label url:(NSString *)url x:(double)x y:(double)y width:(double)width height:(double)height layer:(NSInteger)layer transparent:(BOOL)transparent bridgeEnabled:(BOOL)bridgeEnabled windowDragRegions:(BOOL)windowDragRegions;
- (BOOL)setWebViewFrameInWindow:(uint64_t)windowId label:(NSString *)label x:(double)x y:(double)y width:(double)width height:(double)height;
- (BOOL)navigateWebViewInWindow:(uint64_t)windowId label:(NSString *)label url:(NSString *)url;
- (BOOL)setWebViewZoomInWindow:(uint64_t)windowId label:(NSString *)label zoom:(double)zoom;
- (BOOL)setWebViewLayerInWindow:(uint64_t)windowId label:(NSString *)label layer:(NSInteger)layer;
- (BOOL)closeWebViewInWindow:(uint64_t)windowId label:(NSString *)label;
- (void)closeWebViewsInWindow:(uint64_t)windowId;
- (NSView *)stackViewForWindowId:(uint64_t)windowId;
- (void)reorderWebViewsInWindow:(uint64_t)windowId;
- (void)setBrowser:(CefRefPtr<CefBrowser>)browser windowId:(uint64_t)windowId;
- (BOOL)webViewGeneration:(uint64_t)generation matchesKey:(NSString *)key;
- (void)setWebViewBrowser:(CefRefPtr<CefBrowser>)browser key:(NSString *)key generation:(uint64_t)generation;
- (void)cleanupClosedWebViewWithKey:(NSString *)key;
- (void)cleanupClosedWebViewWithKey:(NSString *)key generation:(uint64_t)generation;
- (NSString *)fallbackURLForWindowId:(uint64_t)windowId;
- (NSString *)bridgeOriginForWindowId:(uint64_t)windowId webViewLabel:(NSString *)webViewLabel sourceURL:(NSString *)sourceURL;
- (void)receiveBridgePayload:(NSString *)payload origin:(NSString *)origin windowId:(uint64_t)windowId webViewLabel:(NSString *)webViewLabel;
- (void)completeBridgeWithResponse:(NSString *)response;
- (void)completeBridgeWithResponse:(NSString *)response windowId:(uint64_t)windowId;
- (void)completeBridgeWithResponse:(NSString *)response windowId:(uint64_t)windowId webViewLabel:(NSString *)webViewLabel;
- (void)emitEventNamed:(NSString *)name detailJSON:(NSString *)detailJSON windowId:(uint64_t)windowId;
- (void)setShortcutsWithIds:(const char *const *)ids idLengths:(const size_t *)idLengths keys:(const char *const *)keys keyLengths:(const size_t *)keyLengths modifiers:(const uint32_t *)modifiers count:(size_t)count;
- (BOOL)handleShortcutEvent:(NSEvent *)event;
- (void)emitShortcutWithId:(NSString *)identifier key:(NSString *)key modifiers:(uint32_t)modifiers event:(NSEvent *)event;
- (void)trayMenuItemClicked:(NSMenuItem *)menuItem;
- (void)traySegmentChanged:(NSSegmentedControl *)control;
- (void)menuWillOpen:(NSMenu *)menu;
- (NativeSdkChromiumStatusItemEntry *)statusEntryForId:(uint32_t)identifier;
- (NativeSdkChromiumStatusItemEntry *)statusEntryForMenu:(NSMenu *)menu;
- (void)emitStatusCommand:(NSString *)command statusItemId:(uint32_t)statusItemId;
- (void)statusItemActivated:(id)sender;
@end

@implementation NativeSdkChromiumShortcut
@end

@implementation NativeSdkCefTraySegmentedControl
@end

@implementation NativeSdkChromiumStatusItemEntry
@end

@implementation NativeSdkChromiumWindowDelegate

- (void)windowDidResize:(NSNotification *)notification {
    (void)notification;
    [self.host emitResizeForWindowId:self.windowId];
    [self.host emitWindowFrameForWindowId:self.windowId open:YES];
}

- (void)windowDidMove:(NSNotification *)notification {
    (void)notification;
    [self.host emitWindowFrameForWindowId:self.windowId open:YES];
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
    (void)notification;
    [self.host emitWindowFrameForWindowId:self.windowId open:YES];
}

// Mirror of the AppKit host: the tall-titlebar toolbar is pure geometry,
// and fullscreen would otherwise keep it visible as a blank band over
// the app's own header. DID notifications, not WILL — the system
// snapshots and restores toolbar visibility across the transition and
// stomps changes made at the WILL edge; the re-emitted resize makes the
// runtime re-query chrome insets after the toggle.
// Same discipline as the AppKit host: the tall-titlebar toolbar is pure
// geometry, and fullscreen keeps it visible as a blank band over the
// app's own header — hide at the WILL edge so the transition's resizes
// see it, re-assert the restore at the DID edge (the system stomps a
// WILL-edge restore). The chrome re-query rides the contentLayoutRect
// KVO below, which fires only when the band has actually relaid out.
- (void)windowWillEnterFullScreen:(NSNotification *)notification {
    (void)notification;
    [self setToolbarVisible:NO];
}

- (void)windowDidEnterFullScreen:(NSNotification *)notification {
    (void)notification;
    [self setToolbarVisible:NO];
}

- (void)windowWillExitFullScreen:(NSNotification *)notification {
    (void)notification;
    [self setToolbarVisible:YES];
}

- (void)windowDidExitFullScreen:(NSNotification *)notification {
    (void)notification;
    [self setToolbarVisible:YES];
}

- (void)setToolbarVisible:(BOOL)visible {
    NSWindow *window = self.host.windows[@(self.windowId)];
    if (!window.toolbar) return;
    window.toolbar.visible = visible;
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    (void)object;
    (void)change;
    (void)context;
    if (![keyPath isEqualToString:@"contentLayoutRect"]) return;
    [self.host emitResizeForWindowId:self.windowId];
}

// close_policy .hide: the user's close affordance hides the window
// instead of closing it (mirrors the AppKit host). Runtime closes
// never route through performClose: here, so they bypass this hook by
// construction.
- (BOOL)windowShouldClose:(NSWindow *)sender {
    (void)sender;
    NSNumber *policy = self.host.windowClosePolicies[@(self.windowId)];
    if (policy.intValue != 1) return YES;
    [self.host hideWindowWithId:self.windowId];
    return NO;
}

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    if (self.observesContentLayout) {
        NSWindow *window = self.host.windows[@(self.windowId)];
        [window removeObserver:self forKeyPath:@"contentLayoutRect"];
        self.observesContentLayout = NO;
    }
    // A really-closing window is closed, not hidden: leave the set
    // before the emit so open=false never carries hidden=true.
    [self.host.policyHiddenWindows removeObject:@(self.windowId)];
    [self.host emitWindowFrameForWindowId:self.windowId open:NO];
    [self.host closeWebViewsInWindow:self.windowId];
    NSNumber *key = @(self.windowId);
    [self.host.windowClosePolicies removeObjectForKey:key];
    [self.host.passiveShowWindows removeObject:key];
    [self.host.windows removeObjectForKey:key];
    [self.host.browserContainers removeObjectForKey:key];
    [self.host.delegates removeObjectForKey:key];
    [self.host.bridgeOrigins removeObjectForKey:key];
    [self.host.internalURLPrefixes removeObjectForKey:key];
    [self.host.assetRoots removeObjectForKey:key];
    [self.host.assetEntries removeObjectForKey:key];
    [self.host.assetOrigins removeObjectForKey:key];
    [self.host.windowLabels removeObjectForKey:key];
    [self.host.webviewDeclaredURLs removeObjectForKey:[self.host webViewKeyForWindow:key.unsignedLongLongValue label:@"main"]];
    [self.host.fallbackURLs removeObjectForKey:key];
    if (self.host.browsers) self.host.browsers->erase(self.windowId);
    if (self.host.cefClients) self.host.cefClients->erase(self.windowId);
    if (self.host.windows.count == 0) {
        [self.host emitShutdown];
        [self.host stop];
    }
}

@end

@implementation NativeSdkChromiumAppDelegate

- (void)application:(NSApplication *)application openURLs:(NSArray<NSURL *> *)urls {
    NativeSdkOpenURLs(urls, self.host.deliverOpenURLs);
}

// Dock reopen with no visible windows: re-show policy-hidden windows
// and answer NO (handled); otherwise keep AppKit's default behavior.
- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    (void)sender;
    BOOL handled = !flag && [self.host reopenPolicyHiddenWindows];
    [self.host emitEvent:(native_sdk_appkit_event_t){
        .kind = NATIVE_SDK_APPKIT_EVENT_APP_REOPENED,
        .has_visible_windows = flag,
    }];
    return !handled;
}

@end

@implementation NativeSdkCefDownload
- (void)emit:(NativeSdkCefDownloadState)state {
    if (self.host.didShutdown) return;
    NSString *path = self.destination.path ?: @"";
    [self.host emitEvent:(native_sdk_appkit_event_t){
        .kind = NATIVE_SDK_APPKIT_EVENT_WEBVIEW_DOWNLOAD,
        .window_id = self.windowId, .view_label = self.label.UTF8String, .view_label_len = strlen(self.label.UTF8String),
        .download_id = self.identifier, .download_state = state,
        .download_url = self.url.UTF8String, .download_url_len = strlen(self.url.UTF8String),
        .download_path = path.UTF8String, .download_path_len = strlen(path.UTF8String),
    }];
}

- (void)end:(NativeSdkCefDownloadState)state {
    if (self.host.downloads[@(self.identifier)] != self) return;
    [self.host.downloads removeObjectForKey:@(self.identifier)];
    NSSavePanel *panel = self.panel;
    self.panel = nil;
    if (self.sheetParent && panel) [self.sheetParent endSheet:panel returnCode:NSModalResponseCancel];
    else [panel cancel:nil];
    self.sheetParent = nil;
    self.choose = nullptr;
    if (self.transfer && state != DownloadCompleted) self.transfer->Cancel();
    self.transfer = nullptr;
    if (self.deliveringStarted) dispatch_async(dispatch_get_main_queue(), ^{ [self emit:state]; });
    else [self emit:state];
}

- (BOOL)inUse:(NSURL *)url {
    for (NativeSdkCefDownload *entry in self.host.downloads.allValues) {
        if ([entry.destination isEqual:url]) return YES;
    }
    return NO;
}

- (void)chooseDestination:(NSURL *)url {
    if (!self.choose) return;
    BOOL inUse = url && [self inUse:url];
    if (url) {
        self.destination = url;
        self.deliveringStarted = YES;
        [self emit:DownloadStarted];
        self.deliveringStarted = NO;
        // The runtime can synchronously close the view in the started handler.
        if (!self.choose) return;
    }
    if (!url || inUse) {
        [self end:DownloadFailed];
        return;
    }
    auto callback = self.choose;
    self.choose = nullptr;
    callback->Continue(url.path.UTF8String, false);
}

- (void)beginWithName:(NSString *)name {
    NSWindow *window = self.host.windows[@(self.windowId)];
    if (!window || self.host.downloadPolicy == NativeSdkCefPolicy::Cancel) {
        [self end:DownloadCancelled];
        return;
    }
    NSURL *directory = [NSFileManager.defaultManager URLForDirectory:NSDownloadsDirectory inDomain:NSUserDomainMask
                                                   appropriateForURL:nil create:YES error:NULL];
    if (self.host.downloadPolicy == NativeSdkCefPolicy::DownloadsFolder) {
        NSURL *url = [directory URLByAppendingPathComponent:name isDirectory:NO];
        struct stat info;
        for (NSUInteger i = 1; url; i++) {
            if (lstat(url.fileSystemRepresentation, &info) != 0) {
                if (errno != ENOENT) { url = nil; break; }
                if (![self inUse:url]) break;
            }
            url = [directory URLByAppendingPathComponent:NativeSdkCefPolicy::numberedName(name, i) isDirectory:NO];
        }
        [self chooseDestination:url];
        return;
    }
    self.panel = [NSSavePanel savePanel];
    self.panel.directoryURL = directory;
    self.panel.nameFieldStringValue = name;
    self.sheetParent = NativeSdkSheetParent(window);
    void (^done)(NSModalResponse) = ^(NSModalResponse result) {
        if (!self.panel) return; // Already cancelled by the host.
        NSURL *url = self.panel.URL;
        self.panel = nil;
        self.sheetParent = nil;
        if (result == NSModalResponseOK) [self chooseDestination:url];
        else [self end:DownloadCancelled];
    };
    if (self.sheetParent) [self.panel beginSheetModalForWindow:self.sheetParent completionHandler:done];
    else [self.panel beginWithCompletionHandler:done];
}
@end

@implementation NativeSdkChromiumHost

- (instancetype)initWithAppName:(NSString *)appName displayName:(NSString *)displayName version:(NSString *)version bundleIdentifier:(NSString *)bundleIdentifier aboutDescription:(NSString *)aboutDescription dockVisible:(BOOL)dockVisible title:(NSString *)title x:(double)x y:(double)y width:(double)width height:(double)height restoreFrame:(BOOL)restoreFrame initialPlacement:(int)initialPlacement restorePolicy:(int)restorePolicy titlebarStyle:(int)titlebarStyle {
    self = [super init];
    if (!self) return nil;

    [NativeSdkChromiumApplication sharedApplication];
    NSApplicationActivationPolicy policy = dockVisible ? NSApplicationActivationPolicyRegular : NSApplicationActivationPolicyAccessory;
    [NSApp setActivationPolicy:policy];
    ensureCefInitialized();
    if (!g_cef_initialized) return nil;
    self.appName = appName.length > 0 ? appName : @"native-sdk";
    self.displayName = displayName.length > 0 ? displayName : self.appName;
    self.appVersion = version ?: @"";
    self.updates = [[NativeSdkUpdateController alloc] initWithHost:self bundleIdentifier:bundleIdentifier displayName:self.displayName version:self.appVersion];
    self.aboutDescription = aboutDescription ?: @"";
    [self configureApplication];
    self.windows = [[NSMutableDictionary alloc] init];
    self.windowDragRegionWindows = [[NSMutableSet alloc] init];
    self.browserContainers = [[NSMutableDictionary alloc] init];
    self.delegates = [[NSMutableDictionary alloc] init];
    self.bridgeOrigins = [[NSMutableDictionary alloc] init];
    self.internalURLPrefixes = [[NSMutableDictionary alloc] init];
    self.assetRoots = [[NSMutableDictionary alloc] init];
    self.assetEntries = [[NSMutableDictionary alloc] init];
    self.assetOrigins = [[NSMutableDictionary alloc] init];
    self.windowLabels = [[NSMutableDictionary alloc] init];
    self.fallbackURLs = [[NSMutableDictionary alloc] init];
    self.windowClosePolicies = [[NSMutableDictionary alloc] init];
    self.policyHiddenWindows = [[NSMutableSet alloc] init];
    self.passiveShowWindows = [[NSMutableSet alloc] init];
    self.webviewViews = [[NSMutableDictionary alloc] init];
    self.webviewDeclaredURLs = [[NSMutableDictionary alloc] init];
    self.webviewPendingURLs = [[NSMutableDictionary alloc] init];
    self.webviewPendingZooms = [[NSMutableDictionary alloc] init];
    self.webviewGenerations = [[NSMutableDictionary alloc] init];
    self.closingWebViewKeys = [[NSMutableSet alloc] init];
    self.appTimers = [[NSMutableDictionary alloc] init];
    self.statusItems = [[NSMutableDictionary alloc] init];
    self.nextWebViewGeneration = 1;
    self.cefClients = new std::map<uint64_t, CefRefPtr<NativeSdkCefClient>>();
    self.browsers = new std::map<uint64_t, CefRefPtr<CefBrowser>>();
    self.webviewCefClients = new std::map<std::string, CefRefPtr<NativeSdkCefClient>>();
    self.webviewBrowsers = new std::map<std::string, CefRefPtr<CefBrowser>>();
    self.allowedNavigationOrigins = @[ @"zero://app", @"zero://inline" ];
    self.downloads = [NSMutableDictionary dictionary];
    self.allowedExternalURLs = @[];
    self.externalLinkAction = 0;
    self.shortcuts = @[];

    [self createWindowWithId:1 title:(title.length > 0 ? title : self.appName) label:@"main" x:x y:y width:width height:height restoreFrame:restoreFrame initialPlacement:initialPlacement restorePolicy:restorePolicy resizable:YES titlebarStyle:titlebarStyle windowFlags:0 makeMain:YES];
    self.didShutdown = NO;
    self.pendingPreRunStop = NO;
    self.observesApplicationActivation = NO;
    return self;
}

- (void)configureApplication {
    [[NSProcessInfo processInfo] setProcessName:self.displayName];
    [self buildMenuBar];
}

- (void)buildMenuBar {
    NSMenu *mainMenu = [[NSMenu alloc] initWithTitle:@""];
    [NSApp setMainMenu:mainMenu];

    // Every string the application menu derives \u2014 the bold menu-bar
    // title and the About/Hide/Quit labels \u2014 reads from the one display
    // name, never the binary name. No Settings item: the host has no
    // settings surface to open, and a dead item is worse than none.
    NSMenuItem *appMenuItem = [[NSMenuItem alloc] initWithTitle:self.displayName action:nil keyEquivalent:@""];
    [mainMenu addItem:appMenuItem];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:self.displayName];
    [appMenuItem setSubmenu:appMenu];
    [appMenu addItem:[self menuItem:[NSString stringWithFormat:@"About %@", self.displayName] action:@selector(showAboutPanel:) key:@"" modifiers:0]];
    [self.updates addMenuItemToMenu:appMenu];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItem:[self menuItem:[NSString stringWithFormat:@"Hide %@", self.displayName] action:@selector(hide:) key:@"h" modifiers:NSEventModifierFlagCommand]];
    [appMenu addItem:[self menuItem:@"Hide Others" action:@selector(hideOtherApplications:) key:@"h" modifiers:(NSEventModifierFlagCommand | NSEventModifierFlagOption)]];
    [appMenu addItem:[self menuItem:@"Show All" action:@selector(unhideAllApplications:) key:@"" modifiers:0]];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItem:[self menuItem:[NSString stringWithFormat:@"Quit %@", self.displayName] action:@selector(terminate:) key:@"q" modifiers:NSEventModifierFlagCommand]];

    NSMenuItem *fileMenuItem = [[NSMenuItem alloc] initWithTitle:@"File" action:nil keyEquivalent:@""];
    [mainMenu addItem:fileMenuItem];
    NSMenu *fileMenu = [[NSMenu alloc] initWithTitle:@"File"];
    [fileMenuItem setSubmenu:fileMenu];
    [fileMenu addItem:[self menuItem:@"Close Window" action:@selector(performClose:) key:@"w" modifiers:NSEventModifierFlagCommand]];

    NSMenuItem *editMenuItem = [[NSMenuItem alloc] initWithTitle:@"Edit" action:nil keyEquivalent:@""];
    [mainMenu addItem:editMenuItem];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    [editMenuItem setSubmenu:editMenu];
    [editMenu addItem:[self menuItem:@"Undo" action:@selector(undo:) key:@"z" modifiers:NSEventModifierFlagCommand]];
    [editMenu addItem:[self menuItem:@"Redo" action:@selector(redo:) key:@"Z" modifiers:NSEventModifierFlagCommand]];
    [editMenu addItem:[NSMenuItem separatorItem]];
    [editMenu addItem:[self menuItem:@"Cut" action:@selector(cut:) key:@"x" modifiers:NSEventModifierFlagCommand]];
    [editMenu addItem:[self menuItem:@"Copy" action:@selector(copy:) key:@"c" modifiers:NSEventModifierFlagCommand]];
    [editMenu addItem:[self menuItem:@"Paste" action:@selector(paste:) key:@"v" modifiers:NSEventModifierFlagCommand]];
    [editMenu addItem:[self menuItem:@"Select All" action:@selector(selectAll:) key:@"a" modifiers:NSEventModifierFlagCommand]];

    NSMenuItem *viewMenuItem = [[NSMenuItem alloc] initWithTitle:@"View" action:nil keyEquivalent:@""];
    [mainMenu addItem:viewMenuItem];
    NSMenu *viewMenu = [[NSMenu alloc] initWithTitle:@"View"];
    [viewMenuItem setSubmenu:viewMenu];
    [viewMenu addItem:[self menuItem:@"Reload" action:@selector(reload:) key:@"r" modifiers:NSEventModifierFlagCommand]];
}

- (NSMenuItem *)menuItem:(NSString *)title action:(SEL)action key:(NSString *)key modifiers:(NSEventModifierFlags)modifiers {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:key ?: @""];
    item.keyEquivalentModifierMask = modifiers;
    if ([self respondsToSelector:action]) {
        item.target = self;
    }
    return item;
}

/* The standard About panel, populated explicitly so unbundled dev runs
 * show the manifest identity a packaged bundle reads from Info.plist. */
- (void)showAboutPanel:(id)sender {
    (void)sender;
    NSMutableDictionary<NSAboutPanelOptionKey, id> *options = [[NSMutableDictionary alloc] init];
    options[NSAboutPanelOptionApplicationName] = self.displayName;
    if (self.appVersion.length > 0) {
        options[NSAboutPanelOptionApplicationVersion] = self.appVersion;
        options[NSAboutPanelOptionVersion] = @"";
    }
    if (self.aboutDescription.length > 0) {
        NSDictionary<NSAttributedStringKey, id> *creditAttributes = @{
            NSFontAttributeName : [NSFont systemFontOfSize:11],
            NSForegroundColorAttributeName : NSColor.secondaryLabelColor,
        };
        options[NSAboutPanelOptionCredits] = [[NSAttributedString alloc] initWithString:self.aboutDescription attributes:creditAttributes];
    }
    [NSApp orderFrontStandardAboutPanelWithOptions:options];
}

- (void)reload:(id)sender {
    (void)sender;
    NSWindow *keyWindow = NSApp.keyWindow;
    uint64_t windowId = 1;
    for (NSNumber *key in self.windows) {
        if ([self.windows[key] isEqual:keyWindow]) {
            windowId = key.unsignedLongLongValue;
            break;
        }
    }
    if (self.browsers) {
        auto it = self.browsers->find(windowId);
        if (it != self.browsers->end() && it->second) {
            it->second->ReloadIgnoreCache();
        }
    }
}

- (void)dealloc {
    [self.updates invalidate];
    [self.userNotifications detach];
    if (self.shortcutEventMonitor) {
        [NSEvent removeMonitor:self.shortcutEventMonitor];
        self.shortcutEventMonitor = nil;
    }
    if (self.windowDragEventMonitor) {
        [NSEvent removeMonitor:self.windowDragEventMonitor];
        self.windowDragEventMonitor = nil;
    }
    delete self.webviewCefClients;
    delete self.webviewBrowsers;
    delete self.cefClients;
    delete self.browsers;
}

- (BOOL)createWindowWithId:(uint64_t)windowId title:(NSString *)title label:(NSString *)label x:(double)x y:(double)y width:(double)width height:(double)height restoreFrame:(BOOL)restoreFrame initialPlacement:(int)initialPlacement restorePolicy:(int)restorePolicy resizable:(BOOL)resizable titlebarStyle:(int)titlebarStyle windowFlags:(uint32_t)windowFlags makeMain:(BOOL)makeMain {
    NSNumber *key = @(windowId);
    if (self.windows[key]) return NO;

    (void)restoreFrame; // Persistence opt-in; initialPlacement says whether a frame was found.
    const BOOL restoredPlacement = initialPlacement == 0;
    const BOOL centerOnPrimary = initialPlacement == 2 || (restoredPlacement && restorePolicy == 1);
    NSScreen *primaryScreen = NativeSdkPrimaryScreen();
    NSRect rect = centerOnPrimary
        ? NativeSdkConstrainFrameToScreen(NSMakeRect(0, 0, width, height), primaryScreen)
        : NativeSdkConstrainFrame(NSMakeRect(x, y, width, height));
    NSWindowStyleMask styleMask = NSWindowStyleMaskTitled |
                                  NSWindowStyleMaskClosable |
                                  NSWindowStyleMaskMiniaturizable;
    if (resizable) {
        styleMask |= NSWindowStyleMaskResizable;
    }
    NSWindow *window = [[NSWindow alloc] initWithContentRect:rect
                                                   styleMask:styleMask
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
    if ((windowFlags & (1u << 0)) != 0) {
        window.opaque = NO;
        window.backgroundColor = NSColor.clearColor;
    }
    if ((windowFlags & (1u << 1)) != 0) window.level = NSFloatingWindowLevel;
    if ((windowFlags & (1u << 2)) != 0) window.ignoresMouseEvents = YES;
    if ((windowFlags & (1u << 3)) != 0) [self.passiveShowWindows addObject:key];
    if ((windowFlags & (1u << 4)) != 0) {
        NSWindowCollectionBehavior behavior = window.collectionBehavior;
        behavior &= ~(NSWindowCollectionBehaviorFullScreenPrimary | NSWindowCollectionBehaviorFullScreenAuxiliary);
        window.collectionBehavior = behavior | NSWindowCollectionBehaviorFullScreenNone;
        [window standardWindowButton:NSWindowZoomButton].enabled = NO;
    }
    [window setTitle:title.length > 0 ? title : @"native-sdk"];
    NativeSdkChromiumWindowDelegate *delegate = [[NativeSdkChromiumWindowDelegate alloc] init];
    delegate.host = self;
    delegate.windowId = windowId;
    window.delegate = delegate;
    // Install the final titlebar before converting persisted content
    // geometry back to an outer frame; the conversion must include the
    // actual chrome the window will keep.
    NativeSdkApplyHiddenInsetTitlebar(window, titlebarStyle, delegate);
    if (restoredPlacement) {
        NSRect restoredContentFrame = NSMakeRect(x, y, width, height);
        NSRect restoredWindowFrame = [window frameRectForContentRect:restoredContentFrame];
        restoredWindowFrame = restorePolicy == 1
            ? NativeSdkCenterFrameOnScreen(restoredWindowFrame, primaryScreen)
            : NativeSdkConstrainFrame(restoredWindowFrame);
        [window setFrame:restoredWindowFrame display:NO];
    } else if (initialPlacement == 1) {
        // AppKit adds titlebar chrome to the authored content rectangle;
        // constrain the completed OUTER frame so no chrome escapes the
        // matching or nearest display's visible bounds.
        [window setFrame:NativeSdkConstrainFrame(window.frame) display:NO];
    } else if (centerOnPrimary) {
        [window setFrame:NativeSdkCenterFrameOnScreen(window.frame, primaryScreen) display:NO];
        // Match the system-WebView host and Win32's default placement:
        // secondary windows should reveal the window that opened them,
        // not land directly on top of it.
        NSWindow *referenceWindow = NSApp.keyWindow ?: self.window;
        if (initialPlacement == 2 && restorePolicy == 0 && !makeMain && referenceWindow) {
            NSRect referenceFrame = referenceWindow.frame;
            NSRect cascadedFrame = window.frame;
            cascadedFrame.origin.x = NSMinX(referenceFrame) + 24.0;
            cascadedFrame.origin.y = NSMaxY(referenceFrame) - 24.0 - NSHeight(cascadedFrame);

            NSScreen *referenceScreen = referenceWindow.screen ?: window.screen ?: NSScreen.mainScreen;
            if (referenceScreen) {
                NSRect visibleFrame = referenceScreen.visibleFrame;
                CGFloat maxOriginX = MAX(NSMinX(visibleFrame), NSMaxX(visibleFrame) - NSWidth(cascadedFrame));
                CGFloat maxOriginY = MAX(NSMinY(visibleFrame), NSMaxY(visibleFrame) - NSHeight(cascadedFrame));
                cascadedFrame.origin.x = MIN(MAX(NSMinX(cascadedFrame), NSMinX(visibleFrame)), maxOriginX);
                cascadedFrame.origin.y = MIN(MAX(NSMinY(cascadedFrame), NSMinY(visibleFrame)), maxOriginY);
            }
            [window setFrame:cascadedFrame display:NO];
        }
    }

    NSView *stackRoot = [[NSView alloc] initWithFrame:window.contentView.bounds];
    stackRoot.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    window.contentView = stackRoot;

    NSView *browserContainer = [[NSView alloc] initWithFrame:stackRoot.bounds];
    browserContainer.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    browserContainer.wantsLayer = YES;
    browserContainer.layer.zPosition = 0;
    [stackRoot addSubview:browserContainer positioned:NSWindowAbove relativeTo:nil];

    const bool windowDragRegions = (windowFlags & (1u << 5)) != 0;
    if (windowDragRegions) [self.windowDragRegionWindows addObject:key];
    else [self.windowDragRegionWindows removeObject:key];
    CefRefPtr<NativeSdkCefClient> client = new NativeSdkCefClient(self, windowId, windowDragRegions);

    self.windows[key] = window;
    self.browserContainers[key] = browserContainer;
    self.delegates[key] = delegate;
    self.windowLabels[key] = label.length > 0 ? label : (makeMain ? @"main" : @"");
    (*self.cefClients)[windowId] = client;
    if (makeMain) {
        self.window = window;
        self.browserContainer = browserContainer;
        self.delegate = delegate;
        self.cefClient = client;
    }
    return YES;
}

- (void)orderWindowForImplicitShow:(uint64_t)windowId {
    NSWindow *window = self.windows[@(windowId)];
    if (!window) return;
    if ([self.passiveShowWindows containsObject:@(windowId)]) {
        [window orderFront:nil];
    } else {
        [NSApp activateIgnoringOtherApps:YES];
        [window makeKeyAndOrderFront:nil];
    }
}

- (void)focusWindowWithId:(uint64_t)windowId {
    NSWindow *window = self.windows[@(windowId)];
    if (!window) return;
    [self.policyHiddenWindows removeObject:@(windowId)];
    [NSApp activateIgnoringOtherApps:YES];
    [window makeKeyAndOrderFront:nil];
    [self emitWindowFrameForWindowId:windowId open:YES];
}

// close_policy .hide, the hiding half (mirrors the AppKit host): order
// the window out, keep every host record, report the state on the
// frame channel. The windows dictionary still owns the window, so the
// count never reaches zero and no shutdown emits.
- (void)hideWindowWithId:(uint64_t)windowId {
    NSWindow *window = self.windows[@(windowId)];
    if (!window) return;
    [self.policyHiddenWindows addObject:@(windowId)];
    [window orderOut:nil];
    [self emitWindowFrameForWindowId:windowId open:YES];
}

// The counterpart show verb: back to the glass, app activated.
// SYNCHRONOUS on the main thread, exactly closeWindowWithId:'s
// discipline (direct on main, dispatch_sync hop otherwise) — never a
// queued dispatch_async. A show that returns success while its block
// is still queued leaves the window in policyHiddenWindows during the
// runtime's post-success bookkeeping, so frame emits in that gap carry
// {focused:true, hidden:true}; and a show-then-close in one dispatch
// re-orders — the queued show lands AFTER the synchronous close and
// puts a retained (ordered-out) closed window back on the glass. The
// window lookup lives INSIDE the block: for an off-main caller the
// main thread may close the window before the hop lands, and the show
// of a window that just left the table must be a no-op, not a
// resurrection.
- (void)showWindowWithId:(uint64_t)windowId {
    void (^showBlock)(void) = ^{
        NSWindow *window = self.windows[@(windowId)];
        if (!window) return;
        [self.policyHiddenWindows removeObject:@(windowId)];
        if (window.miniaturized) [window deminiaturize:nil];
        [self orderWindowForImplicitShow:windowId];
        [self emitWindowFrameForWindowId:windowId open:YES];
    };
    if ([NSThread isMainThread]) {
        showBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), showBlock);
    }
}

// The real OS minimize verb, same synchronous main-thread discipline
// as showWindowWithId: above (and for the same reason: a queued
// miniaturize captured past a synchronous close genies an app-closed,
// ordered-out window into the Dock). No frame emit — minimize moves no
// runtime-mirrored window state; the host's occlusion reporting
// follows from the OS state itself.
- (void)miniaturizeWindowWithId:(uint64_t)windowId {
    void (^miniaturizeBlock)(void) = ^{
        NSWindow *window = self.windows[@(windowId)];
        if (!window) return;
        [window miniaturize:nil];
    };
    if ([NSThread isMainThread]) {
        miniaturizeBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), miniaturizeBlock);
    }
}

// Dock reopen consequence: re-show every policy-hidden window.
// Returns whether any was re-shown.
- (BOOL)reopenPolicyHiddenWindows {
    if (self.policyHiddenWindows.count == 0) return NO;
    for (NSNumber *key in [self.policyHiddenWindows copy]) {
        [self showWindowWithId:key.unsignedLongLongValue];
    }
    return YES;
}

- (void)closeWindowWithId:(uint64_t)windowId {
    void (^closeBlock)(void) = ^{
        NSWindow *window = self.windows[@(windowId)];
        if (!window) {
            return;
        }
        [self closeWebViewsInWindow:windowId];
        if (self.browsers) {
            auto it = self.browsers->find(windowId);
            if (it != self.browsers->end() && it->second) {
                // This branch is a close EXIT that never reaches
                // windowWillClose (the window is ordered out, not
                // NSWindow-closed), so it must do the delegate's
                // policy-hidden cleanup itself: leave the set BEFORE the
                // emit — the frame encoder derives hidden from set
                // membership, and open=false must never carry
                // hidden=true — and so the Dock-reopen handler (which
                // re-shows every set member) can never resurrect a
                // window the app closed. After this, set membership
                // implies a live, policy-hidden window: only
                // hideWindowWithId adds (the user close of a live
                // window), and every close exit removes.
                [self.policyHiddenWindows removeObject:@(windowId)];
                [window orderOut:nil];
                [self emitWindowFrameForWindowId:windowId open:NO];
                return;
            }
        }
        [window close];
    };
    if ([NSThread isMainThread]) {
        closeBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), closeBlock);
    }
}

- (void)runWithCallback:(native_sdk_appkit_event_callback_t)callback context:(void *)context {
    if (!self.windowDragEventMonitor) {
        __weak NativeSdkChromiumHost *weakSelf = self;
        self.windowDragEventMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown handler:^NSEvent *(NSEvent *event) {
            NativeSdkChromiumHost *host = weakSelf;
            if (!host) return event;
            for (const auto &entry : *host.browsers) {
                auto client = host.cefClients->find(entry.first);
                if (client != host.cefClients->end() && client->second->HandleWindowDragPress(entry.second, event)) return nil;
            }
            for (const auto &entry : *host.webviewBrowsers) {
                auto client = host.webviewCefClients->find(entry.first);
                if (client != host.webviewCefClients->end() && client->second->HandleWindowDragPress(entry.second, event)) return nil;
            }
            return event;
        }];
    }

    self.callback = callback;
    self.context = context;

    // An embedding app keeps its own delegate and handles system open requests itself.
    if (!NSApp.delegate) {
        NativeSdkChromiumAppDelegate *reopenDelegate = [[NativeSdkChromiumAppDelegate alloc] init];
        reopenDelegate.host = self;
        self.reopenDelegate = reopenDelegate;
        NSApp.delegate = reopenDelegate;
    }

    if (![self.policyHiddenWindows containsObject:@1]) [self orderWindowForImplicitShow:1];
    if (!self.shortcutEventMonitor) {
        __weak NativeSdkChromiumHost *weakSelf = self;
        self.shortcutEventMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *event) {
            NativeSdkChromiumHost *strongSelf = weakSelf;
            if (strongSelf && [strongSelf handleShortcutEvent:event]) return nil;
            return event;
        }];
    }

    [self emitEvent:(native_sdk_appkit_event_t){ .kind = NATIVE_SDK_APPKIT_EVENT_START }];
    // A VALID quit can arrive during the START dispatch (an update that
    // returns fx.quitApp() at boot). Pre-run there is no queue turn to
    // defer it to, so native_sdk_appkit_request_stop parked it — and
    // THIS is its drain point: emitShutdown + stop run at top level,
    // after the START dispatch has committed to the session recorder,
    // never nested inside it (a nested emit seals the journal before
    // the start record commits and replay refuses the recording).
    [self drainPendingPreRunStop];
    // A failed START handler requests shutdown synchronously, before the
    // CEF loop exists. Honor the request
    // here instead of stranding a live app behind a blank window. (That
    // request is the HOST side's native_sdk_appkit_stop, which keeps its
    // inline pre-run emit — distinct from the quit verb's pending flag
    // drained above.)
    if (self.didShutdown) {
        shutdownCefIfNeeded();
        return;
    }
    [self emitResize];
    [self emitWindowFrameForWindowId:1 open:YES];
    // The resize/window-frame emits above are pre-run dispatches too —
    // a boot command's update can return the quit verb during either.
    // Drain the parked quit here at top level before the run-loop
    // machinery arms; when it drains, the app never enters the CEF loop.
    if ([self drainPendingPreRunStop]) {
        shutdownCefIfNeeded();
        return;
    }
    [self startApplicationActivationObservers];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:(1.0 / 60.0)
                                                 target:self
                                               selector:@selector(emitFrame)
                                               userInfo:nil
                                                repeats:YES];
    [self.updates checkOnStartIfConfigured];
    // CEF owns the outer message loop. Pumping it from a frame timer
    // nests event dispatch inside AppKit and lets a CEF turn consume the
    // event intended to wake AppKit after a stop request.
    self.cefLoopRunning = YES;
    CefRunMessageLoop();
    self.cefLoopRunning = NO;
    shutdownCefIfNeeded();
}

- (void)stop {
    [self.timer invalidate];
    self.timer = nil;
    [self invalidateAppTimers];
    if (self.shortcutEventMonitor) {
        [NSEvent removeMonitor:self.shortcutEventMonitor];
        self.shortcutEventMonitor = nil;
    }
    [self stopApplicationActivationObservers];
    for (auto &entry : *self.cefClients) entry.second->CancelPageRequests();
    for (auto &entry : *self.webviewCefClients) entry.second->CancelPageRequests();
    if (self.browsers) {
        for (auto &entry : *self.browsers) {
            if (entry.second) entry.second->GetHost()->CloseBrowser(true);
        }
    } else if (self.browser) {
        self.browser->GetHost()->CloseBrowser(true);
    }
    if (self.cefLoopRunning) {
        self.cefLoopRunning = NO;
        CefQuitMessageLoop();
    }
}

/* Drain the quit verb a pre-run dispatch parked (see
 * native_sdk_appkit_request_stop): emitShutdown + stop at TOP LEVEL,
 * strictly after the requesting dispatch returned, so the session
 * recorder commits the requesting event before the shutdown record
 * seals the journal. Answers YES only when it drained; a request that
 * raced an already-emitted shutdown (a failed emit's inline stop) is
 * consumed without a second emit. */
- (BOOL)drainPendingPreRunStop {
    if (!self.pendingPreRunStop) return NO;
    self.pendingPreRunStop = NO;
    if (self.didShutdown) return NO;
    [self emitShutdown];
    [self stop];
    return YES;
}

- (void)emitEvent:(native_sdk_appkit_event_t)event {
    if (self.callback) self.callback(self.context, &event);
}

- (void)emitViewFocusedForWindowId:(uint64_t)windowId label:(NSString *)label {
    NSWindow *window = self.windows[@(windowId)] ?: (windowId == 1 ? self.window : nil);
    if (!window || label.length == 0) return;
    const char *labelBytes = label.UTF8String ?: "";
    [self emitEvent:(native_sdk_appkit_event_t){
        .kind = NATIVE_SDK_APPKIT_EVENT_VIEW_FOCUSED,
        .window_id = windowId,
        .view_label = labelBytes,
        .view_label_len = strlen(labelBytes),
    }];
}

- (void)startApplicationActivationObservers {
    if (self.observesApplicationActivation) return;
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(applicationDidBecomeActive:) name:NSApplicationDidBecomeActiveNotification object:NSApp];
    [center addObserver:self selector:@selector(applicationDidResignActive:) name:NSApplicationDidResignActiveNotification object:NSApp];
    self.observesApplicationActivation = YES;
}

- (void)stopApplicationActivationObservers {
    if (!self.observesApplicationActivation) return;
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center removeObserver:self name:NSApplicationDidBecomeActiveNotification object:NSApp];
    [center removeObserver:self name:NSApplicationDidResignActiveNotification object:NSApp];
    self.observesApplicationActivation = NO;
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    (void)notification;
    [self emitEvent:(native_sdk_appkit_event_t){ .kind = NATIVE_SDK_APPKIT_EVENT_APP_ACTIVATED }];
}

- (void)applicationDidResignActive:(NSNotification *)notification {
    (void)notification;
    [self emitEvent:(native_sdk_appkit_event_t){ .kind = NATIVE_SDK_APPKIT_EVENT_APP_DEACTIVATED }];
}

- (NativeSdkUserNotifications *)ensureUserNotifications {
    if (self.userNotifications) return self.userNotifications;
    NativeSdkUserNotifications *notifications = [[NativeSdkUserNotifications alloc] init];
    __weak NativeSdkChromiumHost *weakSelf = self;
    notifications.activationHandler = ^(NSString *token, int activation) {
        NativeSdkChromiumHost *strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf emitEvent:(native_sdk_appkit_event_t){
            .kind = NATIVE_SDK_APPKIT_EVENT_NOTIFICATION_ACTIVATION,
            .window_id = 1,
            .command_name = token.UTF8String ?: "",
            .command_name_len = [token lengthOfBytesUsingEncoding:NSUTF8StringEncoding],
            .notification_activation = activation,
        }];
    };
    self.userNotifications = notifications;
    return notifications;
}

- (void)emitResize {
    [self emitResizeForWindowId:1];
}

- (void)emitResizeForWindowId:(uint64_t)windowId {
    NSWindow *window = self.windows[@(windowId)] ?: self.window;
    CefRefPtr<CefBrowser> browser;
    if (self.browsers) {
        auto it = self.browsers->find(windowId);
        if (it != self.browsers->end()) browser = it->second;
    }
    NSRect bounds = window.contentView.bounds;
    if (browser) browser->GetHost()->WasResized();
    [self emitEvent:(native_sdk_appkit_event_t){
        .kind = NATIVE_SDK_APPKIT_EVENT_RESIZE,
        .window_id = windowId,
        .width = bounds.size.width,
        .height = bounds.size.height,
        .scale = window.backingScaleFactor,
    }];
}

- (void)emitWindowFrameForWindowId:(uint64_t)windowId open:(BOOL)open {
    NSWindow *window = self.windows[@(windowId)] ?: self.window;
    NSString *label = self.windowLabels[@(windowId)] ?: @"";
    // The frame event's rect is the CONTENT rect in screen coordinates,
    // never window.frame: consumers treat these numbers as content
    // geometry (shell layout, the resize channel, window-state
    // persistence, and the initWithContentRect: round-trip) — see the
    // AppKit host's emitWindowFrameForWindowId:.
    NSRect frame = [window contentRectForFrameRect:window.frame];
    [self emitEvent:(native_sdk_appkit_event_t){
        .kind = NATIVE_SDK_APPKIT_EVENT_WINDOW_FRAME,
        .window_id = windowId,
        .width = frame.size.width,
        .height = frame.size.height,
        .scale = window.backingScaleFactor,
        .x = frame.origin.x,
        .y = frame.origin.y,
        .open = open ? 1 : 0,
        .focused = window.isKeyWindow ? 1 : 0,
        // Host truth: any frame emit while the window sits in the
        // policy-hidden set carries the hidden flag.
        .maximized = (window.styleMask & NSWindowStyleMaskResizable) && !(window.styleMask & NSWindowStyleMaskFullScreen) && !window.isMiniaturized && window.isZoomed,
        .hidden = [self.policyHiddenWindows containsObject:@(windowId)] ? 1 : 0,
        .label = label.UTF8String,
        .label_len = [label lengthOfBytesUsingEncoding:NSUTF8StringEncoding],
    }];
}

- (void)emitFrame {
    [self emitEvent:(native_sdk_appkit_event_t){ .kind = NATIVE_SDK_APPKIT_EVENT_FRAME }];
}

- (void)emitShutdown {
    if (self.didShutdown) return;
    self.didShutdown = YES;
    [self emitEvent:(native_sdk_appkit_event_t){ .kind = NATIVE_SDK_APPKIT_EVENT_SHUTDOWN }];
}

/* App timers and cross-thread wake, mirrored from the AppKit host: the
 * runtime's scheduler and effect queue rely on TIMER/WAKE events on both
 * engines. */
- (void)startAppTimerWithId:(uint64_t)timerId intervalNs:(uint64_t)intervalNs repeats:(BOOL)repeats {
    NSNumber *key = @(timerId);
    [self.appTimers[key] invalidate];
    NSTimeInterval interval = (NSTimeInterval)intervalNs / 1000000000.0;
    // Common modes: a timer must keep firing while the user holds a menu
    // open or live-resizes the window (same discipline as the AppKit host).
    NSTimer *app_timer = [NSTimer timerWithTimeInterval:interval
                                                 target:self
                                               selector:@selector(appTimerFired:)
                                               userInfo:@{ @"id": key, @"repeats": @(repeats) }
                                                repeats:repeats];
    [[NSRunLoop mainRunLoop] addTimer:app_timer forMode:NSRunLoopCommonModes];
    self.appTimers[key] = app_timer;
}

- (void)cancelAppTimerWithId:(uint64_t)timerId {
    NSNumber *key = @(timerId);
    [self.appTimers[key] invalidate];
    [self.appTimers removeObjectForKey:key];
}

- (void)appTimerFired:(NSTimer *)timer {
    NSDictionary *info = (NSDictionary *)timer.userInfo;
    NSNumber *key = info[@"id"];
    if (!key) return;
    // A non-repeating timer invalidates itself after this fire; drop the
    // bookkeeping entry before the callback so it may start a replacement
    // timer with the same id.
    if (![info[@"repeats"] boolValue] && self.appTimers[key] == timer) {
        [self.appTimers removeObjectForKey:key];
    }
    [self emitEvent:(native_sdk_appkit_event_t){
        .kind = NATIVE_SDK_APPKIT_EVENT_TIMER,
        .timestamp_ns = NativeSdkChromiumTimestampNanoseconds(),
        .timer_id = key.unsignedLongLongValue,
    }];
}

- (void)invalidateAppTimers {
    for (NSTimer *timer in self.appTimers.allValues) {
        [timer invalidate];
    }
    [self.appTimers removeAllObjects];
}

/* Called from any thread: marshal onto the main queue and emit the WAKE
 * event there, so the runtime's effect-queue drain always runs on the
 * loop thread. */
- (void)wakeFromAnyThread {
    __weak NativeSdkChromiumHost *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        NativeSdkChromiumHost *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.didShutdown) return;
        [strongSelf emitEvent:(native_sdk_appkit_event_t){
            .kind = NATIVE_SDK_APPKIT_EVENT_WAKE,
            .timestamp_ns = NativeSdkChromiumTimestampNanoseconds(),
        }];
    });
}

- (void)loadSource:(NSString *)source kind:(NSInteger)kind assetRoot:(NSString *)assetRoot entry:(NSString *)entry origin:(NSString *)origin spaFallback:(BOOL)spaFallback {
    [self loadSource:source kind:kind assetRoot:assetRoot entry:entry origin:origin spaFallback:spaFallback windowId:1];
}

- (void)loadSource:(NSString *)source kind:(NSInteger)kind assetRoot:(NSString *)assetRoot entry:(NSString *)entry origin:(NSString *)origin spaFallback:(BOOL)spaFallback windowId:(uint64_t)windowId {
    NSString *urlString = source;
    NSString *bridgeOrigin = nil;
    NSString *internalURLPrefix = nil;
    NSString *assetEntryPath = nil;
    if (kind == 0) {
        urlString = temporaryHtmlUrl(source);
        bridgeOrigin = @"zero://inline";
        internalURLPrefix = urlString;
    } else if (kind == 2) {
        NSString *resolvedRoot = NativeSdkResolvedAssetRoot(assetRoot ?: @"");
        NSString *assetEntry = entry.length > 0 ? entry : @"index.html";
        while ([assetEntry hasPrefix:@"/"]) {
            assetEntry = [assetEntry substringFromIndex:1];
        }
        if (assetEntry.length == 0) assetEntry = @"index.html";
        assetEntryPath = assetEntry;
        urlString = [NSURL fileURLWithPath:[resolvedRoot stringByAppendingPathComponent:assetEntry]].absoluteString;
        bridgeOrigin = origin.length > 0 ? origin : @"zero://app";
        internalURLPrefix = [NSURL fileURLWithPath:resolvedRoot isDirectory:YES].absoluteString;
    }
    NSNumber *key = @(windowId);
    self.webviewDeclaredURLs[[self webViewKeyForWindow:windowId label:@"main"]] = urlString;
    if (bridgeOrigin) {
        self.bridgeOrigins[key] = bridgeOrigin;
    } else {
        [self.bridgeOrigins removeObjectForKey:key];
    }
    if (internalURLPrefix) {
        self.internalURLPrefixes[key] = internalURLPrefix;
    } else {
        [self.internalURLPrefixes removeObjectForKey:key];
    }
    if (kind == 2) {
        self.assetRoots[key] = NativeSdkResolvedAssetRoot(assetRoot ?: @"");
        self.assetEntries[key] = assetEntryPath.length > 0 ? assetEntryPath : @"index.html";
        self.assetOrigins[key] = bridgeOrigin.length > 0 ? bridgeOrigin : @"zero://app";
    } else {
        [self.assetRoots removeObjectForKey:key];
        [self.assetEntries removeObjectForKey:key];
        [self.assetOrigins removeObjectForKey:key];
    }
    if (kind == 2 && spaFallback) {
        self.fallbackURLs[key] = urlString;
    } else {
        [self.fallbackURLs removeObjectForKey:key];
    }
    NSView *container = self.browserContainers[@(windowId)] ?: self.browserContainer;
    CefRefPtr<CefBrowser> browser;
    if (self.browsers) {
        auto browser_it = self.browsers->find(windowId);
        if (browser_it != self.browsers->end()) browser = browser_it->second;
    }
    if (browser) {
        browser->GetMainFrame()->LoadURL(std::string(urlString.UTF8String));
        return;
    }

    CefWindowInfo windowInfo;
    CefRect rect(0, 0, container.bounds.size.width, container.bounds.size.height);
    windowInfo.SetAsChild((__bridge void *)container, rect);
    CefBrowserSettings browserSettings;
    CefRefPtr<NativeSdkCefClient> client = (*self.cefClients)[windowId];
    int denied = windowId != 1 ? 3 : (self.permissions.camera == NativeSdkCefPolicy::Deny ? 1 : 0) |
                                     (self.permissions.microphone == NativeSdkCefPolicy::Deny ? 2 : 0);
    CefBrowserHost::CreateBrowser(windowInfo, client.get(), std::string(urlString.UTF8String), browserSettings,
                                 NativeSdkCefExtraInfo(true, [self.windowDragRegionWindows containsObject:@(windowId)], denied), nullptr);
}

- (NSString *)webViewKeyForWindow:(uint64_t)windowId label:(NSString *)label {
    return [NSString stringWithFormat:@"%llu:%@", windowId, label ?: @""];
}

- (NSView *)stackViewForWindowId:(uint64_t)windowId {
    NSWindow *window = self.windows[@(windowId)] ?: (windowId == 1 ? self.window : nil);
    return window.contentView;
}

- (NSRect)webViewFrameForContainer:(NSView *)container x:(double)x y:(double)y width:(double)width height:(double)height {
    CGFloat nativeY = container.isFlipped ? y : container.bounds.size.height - y - height;
    return NSMakeRect(x, nativeY, width, height);
}

- (BOOL)createWebViewInWindow:(uint64_t)windowId label:(NSString *)label url:(NSString *)url x:(double)x y:(double)y width:(double)width height:(double)height layer:(NSInteger)layer transparent:(BOOL)transparent bridgeEnabled:(BOOL)bridgeEnabled windowDragRegions:(BOOL)windowDragRegions {
    if (label.length == 0 || url.length == 0 || width <= 0 || height <= 0 || x < 0 || y < 0) return NO;
    NSView *container = self.browserContainers[@(windowId)] ?: (windowId == 1 ? self.browserContainer : nil);
    NSView *stackView = [self stackViewForWindowId:windowId];
    if (!container || !stackView) return NO;
    NSURL *targetURL = [NSURL URLWithString:url];
    if (!targetURL || ![self allowsNavigationURL:targetURL windowId:windowId policy:native_sdk_webview_policy(self.webViewPolicies, label.UTF8String)]) return NO;
    NSString *resolvedURL = [self resolvedWebViewURLString:url windowId:windowId];
    if (resolvedURL.length == 0) return NO;
    NSString *key = [self webViewKeyForWindow:windowId label:label];
    if (self.webviewViews[key]) return NO;

    NSView *webview = [[NSView alloc] initWithFrame:[self webViewFrameForContainer:stackView x:x y:y width:width height:height]];
    webview.frame = [self webViewFrameForContainer:stackView x:x y:y width:width height:height];
    webview.autoresizingMask = NSViewNotSizable;
    webview.wantsLayer = YES;
    webview.layer.zPosition = layer;
    if (transparent) webview.layer.backgroundColor = NSColor.clearColor.CGColor;
    [stackView addSubview:webview positioned:NSWindowAbove relativeTo:nil];
    self.webviewDeclaredURLs[key] = resolvedURL;
    self.webviewViews[key] = webview;
    uint64_t generation = self.nextWebViewGeneration++;
    if (self.nextWebViewGeneration == 0) self.nextWebViewGeneration = 1;
    self.webviewGenerations[key] = @(generation);
    [self reorderWebViewsInWindow:windowId];

    std::string keyString(key.UTF8String);
    CefRefPtr<NativeSdkCefClient> client = new NativeSdkCefClient(self, windowId, keyString, generation, bridgeEnabled, windowDragRegions);
    if (self.webviewCefClients) (*self.webviewCefClients)[keyString] = client;
    CefWindowInfo windowInfo;
    CefRect rect(0, 0, webview.bounds.size.width, webview.bounds.size.height);
    windowInfo.SetAsChild((__bridge void *)webview, rect);
    CefBrowserSettings browserSettings;
    CefBrowserHost::CreateBrowser(windowInfo, client.get(), std::string(resolvedURL.UTF8String), browserSettings, NativeSdkCefExtraInfo(bridgeEnabled, windowDragRegions, 3), nullptr);
    return YES;
}

- (BOOL)setWebViewFrameInWindow:(uint64_t)windowId label:(NSString *)label x:(double)x y:(double)y width:(double)width height:(double)height {
    if (label.length == 0 || width <= 0 || height <= 0 || x < 0 || y < 0) return NO;
    NSView *container = self.browserContainers[@(windowId)] ?: (windowId == 1 ? self.browserContainer : nil);
    if ([label isEqualToString:@"main"]) {
        if (!container) return NO;
        NSView *parent = [self stackViewForWindowId:windowId];
        if (!parent) return NO;
        container.autoresizingMask = NSViewNotSizable;
        container.frame = [self webViewFrameForContainer:parent x:x y:y width:width height:height];
        [self reorderWebViewsInWindow:windowId];
        if (self.browsers) {
            auto it = self.browsers->find(windowId);
            if (it != self.browsers->end() && it->second) it->second->GetHost()->WasResized();
        }
        return YES;
    }
    NSView *webview = self.webviewViews[[self webViewKeyForWindow:windowId label:label]];
    NSView *stackView = [self stackViewForWindowId:windowId];
    if (!container || !stackView || !webview) return NO;
    webview.frame = [self webViewFrameForContainer:stackView x:x y:y width:width height:height];
    [self reorderWebViewsInWindow:windowId];
    std::string keyString([self webViewKeyForWindow:windowId label:label].UTF8String);
    if (self.webviewBrowsers) {
        auto it = self.webviewBrowsers->find(keyString);
        if (it != self.webviewBrowsers->end() && it->second) it->second->GetHost()->WasResized();
    }
    return YES;
}

- (BOOL)navigateWebViewInWindow:(uint64_t)windowId label:(NSString *)label url:(NSString *)url {
    if (label.length == 0 || url.length == 0) return NO;
    NSURL *targetURL = [NSURL URLWithString:url];
    if (!targetURL || ![self allowsNavigationURL:targetURL windowId:windowId policy:native_sdk_webview_policy(self.webViewPolicies, label.UTF8String)]) return NO;
    NSString *resolvedURL = [self resolvedWebViewURLString:url windowId:windowId];
    if (resolvedURL.length == 0) return NO;
    if ([label isEqualToString:@"main"]) {
        if (self.browsers) {
            auto it = self.browsers->find(windowId);
            if (it != self.browsers->end() && it->second) {
                self.webviewDeclaredURLs[[self webViewKeyForWindow:windowId label:label]] = resolvedURL;
                it->second->GetMainFrame()->LoadURL(std::string(resolvedURL.UTF8String));
                return YES;
            }
        }
        return NO;
    }
    NSView *webview = self.webviewViews[[self webViewKeyForWindow:windowId label:label]];
    if (!webview) return NO;
    self.webviewDeclaredURLs[[self webViewKeyForWindow:windowId label:label]] = resolvedURL;
    std::string keyString([self webViewKeyForWindow:windowId label:label].UTF8String);
    if (self.webviewBrowsers) {
        auto it = self.webviewBrowsers->find(keyString);
        if (it != self.webviewBrowsers->end() && it->second) {
            it->second->GetMainFrame()->LoadURL(std::string(resolvedURL.UTF8String));
            return YES;
        }
    }
    self.webviewPendingURLs[[self webViewKeyForWindow:windowId label:label]] = resolvedURL;
    return YES;
}

- (void)reloadWebViewInWindow:(uint64_t)windowId label:(NSString *)label {
    NSString *key = [self webViewKeyForWindow:windowId label:label];
    NSString *url = self.webviewDeclaredURLs[key];
    if (!url || [self.closingWebViewKeys containsObject:key]) return;
    CefRefPtr<CefBrowser> browser;
    if ([label isEqualToString:@"main"] && self.browsers) {
        auto it = self.browsers->find(windowId);
        if (it != self.browsers->end()) browser = it->second;
    } else if (self.webviewBrowsers) {
        auto it = self.webviewBrowsers->find(std::string(key.UTF8String));
        if (it != self.webviewBrowsers->end()) browser = it->second;
    }
    if (browser && browser->GetMainFrame()) browser->GetMainFrame()->LoadURL(std::string(url.UTF8String));
}

- (BOOL)setWebViewZoomInWindow:(uint64_t)windowId label:(NSString *)label zoom:(double)zoom {
    if (label.length == 0 || zoom < 0.25 || zoom > 5.0) return NO;
    const double zoomLevel = log(zoom) / log(1.2);
    if ([label isEqualToString:@"main"]) {
        if (self.browsers) {
            auto it = self.browsers->find(windowId);
            if (it != self.browsers->end() && it->second) {
                it->second->GetHost()->SetZoomLevel(zoomLevel);
                return YES;
            }
        }
        return NO;
    }
    NSString *key = [self webViewKeyForWindow:windowId label:label];
    if (!self.webviewViews[key]) return NO;
    std::string keyString(key.UTF8String);
    if (self.webviewBrowsers) {
        auto it = self.webviewBrowsers->find(keyString);
        if (it != self.webviewBrowsers->end() && it->second) {
            it->second->GetHost()->SetZoomLevel(zoomLevel);
            [self.webviewPendingZooms removeObjectForKey:key];
            return YES;
        }
    }
    self.webviewPendingZooms[key] = @(zoom);
    return YES;
}

- (BOOL)setWebViewLayerInWindow:(uint64_t)windowId label:(NSString *)label layer:(NSInteger)layer {
    if (label.length == 0) return NO;
    if ([label isEqualToString:@"main"]) {
        NSView *container = self.browserContainers[@(windowId)] ?: (windowId == 1 ? self.browserContainer : nil);
        if (!container) return NO;
        container.wantsLayer = YES;
        container.layer.zPosition = layer;
        [self reorderWebViewsInWindow:windowId];
        return YES;
    }
    NSView *webview = self.webviewViews[[self webViewKeyForWindow:windowId label:label]];
    if (!webview) return NO;
    webview.wantsLayer = YES;
    webview.layer.zPosition = layer;
    [self reorderWebViewsInWindow:windowId];
    return YES;
}

- (BOOL)closeWebViewInWindow:(uint64_t)windowId label:(NSString *)label {
    NSString *key = [self webViewKeyForWindow:windowId label:label];
    if ([self.closingWebViewKeys containsObject:key]) return YES;
    NSView *webview = self.webviewViews[key];
    if (!webview) return NO;
    std::string keyString(key.UTF8String);
    [self.closingWebViewKeys addObject:key];
    [self.webviewDeclaredURLs removeObjectForKey:key];
    [self.webviewPendingURLs removeObjectForKey:key];
    [self.webviewPendingZooms removeObjectForKey:key];
    CefRefPtr<CefBrowser> browser;
    if (self.webviewBrowsers) {
        auto browser_it = self.webviewBrowsers->find(keyString);
        if (browser_it != self.webviewBrowsers->end() && browser_it->second) {
            browser = browser_it->second;
        }
    }
    auto client = self.webviewCefClients->find(keyString);
    if (client != self.webviewCefClients->end()) client->second->CancelPageRequests();
    if (browser) browser->GetHost()->CloseBrowser(true);
    [self cleanupClosedWebViewWithKey:key];
    return YES;
}

- (void)closeWebViewsInWindow:(uint64_t)windowId {
    auto client = self.cefClients->find(windowId);
    if (client != self.cefClients->end()) client->second->CancelPageRequests();
    NSString *prefix = [NSString stringWithFormat:@"%llu:", windowId];
    NSArray<NSString *> *keys = [self.webviewViews.allKeys copy];
    for (NSString *key in keys) {
        if (![key hasPrefix:prefix]) continue;
        NSRange separator = [key rangeOfString:@":"];
        NSString *label = separator.location == NSNotFound ? key : [key substringFromIndex:separator.location + 1];
        [self closeWebViewInWindow:windowId label:label];
    }
}

- (void)reorderWebViewsInWindow:(uint64_t)windowId {
    NSView *stackView = [self stackViewForWindowId:windowId];
    if (!stackView) return;

    NSMutableArray<NSView *> *views = [[NSMutableArray alloc] init];
    NSView *mainView = self.browserContainers[@(windowId)] ?: (windowId == 1 ? self.browserContainer : nil);
    if (mainView && mainView.superview == stackView) {
        mainView.wantsLayer = YES;
        [views addObject:mainView];
    }

    NSString *prefix = [NSString stringWithFormat:@"%llu:", windowId];
    for (NSString *key in self.webviewViews) {
        if (![key hasPrefix:prefix]) continue;
        NSView *webView = self.webviewViews[key];
        if (webView && webView.superview == stackView) {
            webView.wantsLayer = YES;
            [views addObject:webView];
        }
    }

    [views sortUsingComparator:^NSComparisonResult(NSView *first, NSView *second) {
        CGFloat firstLayer = first.layer.zPosition;
        CGFloat secondLayer = second.layer.zPosition;
        if (firstLayer < secondLayer) return NSOrderedAscending;
        if (firstLayer > secondLayer) return NSOrderedDescending;
        NSUInteger firstIndex = [stackView.subviews indexOfObjectIdenticalTo:first];
        NSUInteger secondIndex = [stackView.subviews indexOfObjectIdenticalTo:second];
        if (firstIndex < secondIndex) return NSOrderedAscending;
        if (firstIndex > secondIndex) return NSOrderedDescending;
        return NSOrderedSame;
    }];

    NSView *previous = nil;
    for (NSView *view in views) {
        [stackView addSubview:view positioned:NSWindowAbove relativeTo:previous];
        previous = view;
    }
}

- (void)setAllowedNavigationOrigins:(NSArray<NSString *> *)origins externalURLs:(NSArray<NSString *> *)externalURLs externalAction:(NSInteger)externalAction {
    self.allowedNavigationOrigins = origins.count > 0 ? origins : @[ @"zero://app", @"zero://inline" ];
    self.allowedExternalURLs = externalURLs ?: @[];
    self.externalLinkAction = externalAction;
}

- (BOOL)isInternalURL:(NSURL *)url {
    NSString *absolute = url.absoluteString ?: @"";
    for (NSString *prefix in self.internalURLPrefixes.allValues) {
        if ([absolute hasPrefix:prefix]) return YES;
    }
    return NO;
}

- (BOOL)isInternalURL:(NSURL *)url windowId:(uint64_t)windowId {
    NSString *prefix = self.internalURLPrefixes[@(windowId)];
    NSString *absolute = url.absoluteString ?: @"";
    return prefix.length > 0 && [absolute hasPrefix:prefix];
}

- (BOOL)allowsNavigationURL:(NSURL *)url windowId:(uint64_t)windowId policy:(const native_sdk_webview_policy_t *)policy {
    if (policy) {
        // Bundled documents are served from file: in Chromium. Match their
        // logical origin, including when Chromium follows a link or redirect.
        if (url.isFileURL && [self isInternalURL:url windowId:windowId]) {
            NSString *prefix = self.internalURLPrefixes[@(windowId)];
            NSString *origin = self.bridgeOrigins[@(windowId)];
            NSString *logical = [origin stringByAppendingFormat:@"/%@", [url.absoluteString substringFromIndex:prefix.length]];
            return native_sdk_webview_allows(policy, logical.UTF8String, origin.UTF8String);
        }
        return native_sdk_webview_allows(policy, url.absoluteString.UTF8String, NativeSdkOriginForURL(url).UTF8String);
    }
    if (!url) return YES;
    NSString *scheme = url.scheme.lowercaseString ?: @"";
    if (scheme.length == 0 || [scheme isEqualToString:@"about"]) return YES;
    if ([self isInternalURL:url]) return YES;
    return NativeSdkPolicyListMatches(self.allowedNavigationOrigins, url);
}

- (BOOL)openExternalURLIfAllowed:(NSURL *)url {
    if (self.externalLinkAction != 1) return NO;
    if (!NativeSdkExternalURLListMatches(self.allowedExternalURLs, url)) return NO;
    [[NSWorkspace sharedWorkspace] openURL:url];
    return YES;
}

/* A page asked for a new window: a target=_blank link or window.open.
 * WebViews open none of their own. An external URL that
 * security.navigation.external_links allows goes to the system browser, as
 * it would from the page itself; anything else is dropped with a note on
 * stderr. Only the origin is printed, since query strings can carry tokens.
 * A blob: URL is judged by the origin inside it. */
- (void)refuseNewWindowForURL:(NSURL *)url windowId:(uint64_t)windowId policy:(const native_sdk_webview_policy_t *)policy {
    NSURL *policyURL = url;
    if ([url.scheme.lowercaseString isEqualToString:@"blob"]) {
        NSURL *inner = [NSURL URLWithString:[url.absoluteString substringFromIndex:5]];
        if (inner.scheme.length) policyURL = inner;
    }
    const BOOL own = [self allowsNavigationURL:policy ? url : policyURL windowId:windowId policy:policy];
    if (!own && [self openExternalURLIfAllowed:url]) return;
    NSString *scheme = policyURL.scheme.lowercaseString ?: @"";
    NSString *shown = scheme.length == 0 || [scheme isEqualToString:@"about"]
        ? (policyURL.absoluteString.length ? policyURL.absoluteString : @"about:blank")
        : NativeSdkOriginForURL(policyURL);
    if (own)
        fprintf(stderr, "native-sdk: blocked a new window for %s: WebViews open no windows of their own; open app windows through the window API\n", shown.UTF8String);
    else
        fprintf(stderr, "native-sdk: blocked a new window for %s: security.navigation.external_links does not allow it\n", shown.UTF8String);
}

- (NSString *)resolvedWebViewURLString:(NSString *)url windowId:(uint64_t)windowId {
    NSURL *targetURL = [NSURL URLWithString:url ?: @""];
    if (!targetURL) return nil;
    NSNumber *key = @(windowId);
    NSString *assetOrigin = self.assetOrigins[key];
    NSString *assetRoot = self.assetRoots[key];
    NSString *assetEntry = self.assetEntries[key];
    if (assetOrigin.length == 0 || assetRoot.length == 0) return url;
    if (![NativeSdkOriginForURL(targetURL) isEqualToString:assetOrigin]) return url;

    NSString *relativePath = NativeSdkSafeAssetPath(targetURL, assetEntry.length > 0 ? assetEntry : @"index.html");
    if (!relativePath) return nil;
    NSURL *fileURL = [NSURL fileURLWithPath:[assetRoot stringByAppendingPathComponent:relativePath]];
    NSURLComponents *components = [NSURLComponents componentsWithURL:fileURL resolvingAgainstBaseURL:NO];
    components.query = targetURL.query;
    components.fragment = targetURL.fragment;
    return components.URL.absoluteString ?: fileURL.absoluteString;
}

- (void)setBrowser:(CefRefPtr<CefBrowser>)browser windowId:(uint64_t)windowId {
    if (self.browsers) (*self.browsers)[windowId] = browser;
    if (windowId == 1) self.browser = browser;
}

- (BOOL)webViewGeneration:(uint64_t)generation matchesKey:(NSString *)key {
    NSNumber *current = self.webviewGenerations[key];
    return current && current.unsignedLongLongValue == generation;
}

- (void)setWebViewBrowser:(CefRefPtr<CefBrowser>)browser key:(NSString *)key generation:(uint64_t)generation {
    if (!self.webviewBrowsers || key.length == 0) return;
    if (![self webViewGeneration:generation matchesKey:key] || [self.closingWebViewKeys containsObject:key]) {
        if (browser) browser->GetHost()->CloseBrowser(true);
        return;
    }
    (*self.webviewBrowsers)[std::string(key.UTF8String)] = browser;
    NSString *pendingURL = self.webviewPendingURLs[key];
    if (pendingURL.length > 0 && browser) {
        browser->GetMainFrame()->LoadURL(std::string(pendingURL.UTF8String));
        [self.webviewPendingURLs removeObjectForKey:key];
    }
    NSNumber *pendingZoom = self.webviewPendingZooms[key];
    if (pendingZoom && browser) {
        browser->GetHost()->SetZoomLevel(log(pendingZoom.doubleValue) / log(1.2));
        [self.webviewPendingZooms removeObjectForKey:key];
    }
}

- (void)cleanupClosedWebViewWithKey:(NSString *)key {
    if (key.length == 0) return;
    std::string keyString(key.UTF8String);
    if (self.webviewBrowsers) self.webviewBrowsers->erase(keyString);
    if (self.webviewCefClients) self.webviewCefClients->erase(keyString);
    [self.webviewPendingURLs removeObjectForKey:key];
    [self.webviewPendingZooms removeObjectForKey:key];
    [self.webviewGenerations removeObjectForKey:key];
    [self.webviewViews[key] removeFromSuperview];
    [self.webviewViews removeObjectForKey:key];
    [self.closingWebViewKeys removeObject:key];
}

- (void)cleanupClosedWebViewWithKey:(NSString *)key generation:(uint64_t)generation {
    if (![self webViewGeneration:generation matchesKey:key]) return;
    [self cleanupClosedWebViewWithKey:key];
}

- (NSString *)fallbackURLForWindowId:(uint64_t)windowId {
    return self.fallbackURLs[@(windowId)];
}

- (NSString *)bridgeOriginForWindowId:(uint64_t)windowId webViewLabel:(NSString *)webViewLabel sourceURL:(NSString *)sourceURL {
    NSURL *url = [NSURL URLWithString:sourceURL ?: @""];
    NSString *label = webViewLabel.length > 0 ? webViewLabel : @"main";
    NSString *assetOrigin = self.assetOrigins[@(windowId)];
    if ([label isEqualToString:@"main"]) {
        NSString *origin = self.bridgeOrigins[@(windowId)];
        if (origin.length > 0 && [self isInternalURL:url windowId:windowId]) return origin;
    } else if (assetOrigin.length > 0 && [self isInternalURL:url windowId:windowId]) {
        return assetOrigin;
    }
    return NativeSdkOriginForURL(url);
}

- (void)receiveBridgePayload:(NSString *)payload origin:(NSString *)origin windowId:(uint64_t)windowId webViewLabel:(NSString *)webViewLabel {
    if (!self.bridgeCallback) return;
    NSData *payloadData = [payload dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    NSData *originData = [origin dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    NSData *labelData = [(webViewLabel.length > 0 ? webViewLabel : @"main") dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    self.bridgeCallback(self.bridgeContext, windowId, (const char *)labelData.bytes, labelData.length, (const char *)payloadData.bytes, payloadData.length, (const char *)originData.bytes, originData.length);
}

- (void)completeBridgeWithResponse:(NSString *)response {
    [self completeBridgeWithResponse:response windowId:1 webViewLabel:@"main"];
}

- (void)completeBridgeWithResponse:(NSString *)response windowId:(uint64_t)windowId {
    [self completeBridgeWithResponse:response windowId:windowId webViewLabel:@"main"];
}

- (void)completeBridgeWithResponse:(NSString *)response windowId:(uint64_t)windowId webViewLabel:(NSString *)webViewLabel {
    CefRefPtr<CefBrowser> browser;
    NSString *label = webViewLabel.length > 0 ? webViewLabel : @"main";
    if ([label isEqualToString:@"main"] && self.browsers) {
        auto it = self.browsers->find(windowId);
        if (it != self.browsers->end()) browser = it->second;
    } else if (self.webviewBrowsers) {
        std::string key = std::string([[self webViewKeyForWindow:windowId label:label] UTF8String]);
        auto it = self.webviewBrowsers->find(key);
        if (it != self.webviewBrowsers->end()) browser = it->second;
    }
    if (!browser) return;
    CefRefPtr<CefFrame> frame = browser->GetMainFrame();
    if (!frame) return;
    NSString *script = [NSString stringWithFormat:@"window.zero&&window.zero._complete(%@);", response.length > 0 ? response : @"{}"];
    std::string scriptString(script.UTF8String);
    frame->ExecuteJavaScript(scriptString, frame->GetURL(), 0);
}

- (void)emitEventNamed:(NSString *)name detailJSON:(NSString *)detailJSON windowId:(uint64_t)windowId {
    CefRefPtr<CefBrowser> browser;
    if (self.browsers) {
        auto it = self.browsers->find(windowId);
        if (it != self.browsers->end()) browser = it->second;
    }
    if (!browser) return;
    CefRefPtr<CefFrame> frame = browser->GetMainFrame();
    if (!frame) return;
    NSData *nameData = [NSJSONSerialization dataWithJSONObject:name ?: @"" options:NSJSONWritingFragmentsAllowed error:nil];
    NSString *nameJSON = nameData ? [[NSString alloc] initWithData:nameData encoding:NSUTF8StringEncoding] : @"\"\"";
    NSString *detail = detailJSON.length > 0 ? detailJSON : @"null";
    NSString *script = [NSString stringWithFormat:@"window.zero&&window.zero._emit(%@,%@);", nameJSON, detail];
    frame->ExecuteJavaScript(std::string(script.UTF8String), frame->GetURL(), 0);
}

- (BOOL)handleShortcutEvent:(NSEvent *)event {
    if (event.type != NSEventTypeKeyDown) return NO;
    NSString *key = NativeSdkShortcutKeyForEvent(event);
    if (key.length == 0) return NO;
    BOOL usesImplicitShift = NativeSdkShortcutUsesImplicitShift(key, event);

    for (NSUInteger pass = 0; pass < (usesImplicitShift ? 2 : 1); pass++) {
        BOOL allowImplicitShift = pass == 1;
        for (NativeSdkChromiumShortcut *shortcut in self.shortcuts) {
            if (![shortcut.key isEqualToString:key]) continue;
            if (!NativeSdkShortcutModifiersMatch(shortcut.modifiers, event.modifierFlags, allowImplicitShift)) continue;
            [self emitShortcutWithId:shortcut.identifier key:shortcut.key modifiers:shortcut.modifiers event:event];
            return YES;
        }
    }

    return NO;
}

- (void)emitShortcutWithId:(NSString *)identifier key:(NSString *)key modifiers:(uint32_t)modifiers event:(NSEvent *)event {
    uint64_t windowId = 1;
    NSWindow *window = event.window ?: NSApp.keyWindow;
    for (NSNumber *keyValue in self.windows) {
        if (self.windows[keyValue] == window) {
            windowId = keyValue.unsignedLongLongValue;
            break;
        }
    }
    const char *identifierBytes = identifier.UTF8String ? identifier.UTF8String : "";
    const char *keyBytes = key.UTF8String ? key.UTF8String : "";
    [self emitEvent:(native_sdk_appkit_event_t){
        .kind = NATIVE_SDK_APPKIT_EVENT_SHORTCUT,
        .window_id = windowId,
        .shortcut_id = identifierBytes,
        .shortcut_id_len = [identifier lengthOfBytesUsingEncoding:NSUTF8StringEncoding],
        .shortcut_key = keyBytes,
        .shortcut_key_len = [key lengthOfBytesUsingEncoding:NSUTF8StringEncoding],
        .shortcut_modifiers = modifiers,
    }];
}

- (void)setShortcutsWithIds:(const char *const *)ids idLengths:(const size_t *)idLengths keys:(const char *const *)keys keyLengths:(const size_t *)keyLengths modifiers:(const uint32_t *)modifiers count:(size_t)count {
    NSMutableArray<NativeSdkChromiumShortcut *> *items = [[NSMutableArray alloc] initWithCapacity:count];
    for (size_t index = 0; index < count; index++) {
        NSString *identifier = ids[index] ? [[NSString alloc] initWithBytes:ids[index] length:idLengths[index] encoding:NSUTF8StringEncoding] : @"";
        NSString *key = keys[index] ? [[NSString alloc] initWithBytes:keys[index] length:keyLengths[index] encoding:NSUTF8StringEncoding] : @"";
        if (identifier.length == 0 || key.length == 0) continue;
        NativeSdkChromiumShortcut *shortcut = [[NativeSdkChromiumShortcut alloc] init];
        shortcut.identifier = identifier;
        shortcut.key = key.lowercaseString;
        shortcut.modifiers = modifiers[index];
        [items addObject:shortcut];
    }
    self.shortcuts = items;
}

- (void)trayMenuItemClicked:(NSMenuItem *)menuItem {
    if (self.trayCallback) {
        uint64_t packed = (uint64_t)(NSUInteger)menuItem.tag;
        self.trayCallback(self.trayContext, (uint32_t)(packed >> 32), (uint32_t)packed);
    }
}

- (void)traySegmentChanged:(NSSegmentedControl *)control {
    NSInteger selected = control.selectedSegment;
    if (selected < 0 || !self.trayCallback) return;
    NSInteger itemId = [control tagForSegment:selected];
    if (itemId <= 0) return;
    // Keep the native control on the model-declared selection until the
    // dispatched command commits a new model and rebuilds this menu row.
    NSInteger sourceSelected = [(NativeSdkCefTraySegmentedControl *)control sourceSelectedSegment];
    for (NSInteger index = 0; index < control.segmentCount; index++) {
        [control setSelected:index == sourceSelected forSegment:index];
    }
    self.trayCallback(self.trayContext, (uint32_t)control.tag, (uint32_t)itemId);
}

- (NativeSdkChromiumStatusItemEntry *)statusEntryForId:(uint32_t)identifier {
    return self.statusItems[@(identifier)];
}

- (NativeSdkChromiumStatusItemEntry *)statusEntryForMenu:(NSMenu *)menu {
    for (NativeSdkChromiumStatusItemEntry *entry in self.statusItems.allValues) {
        if (entry.menu == menu) return entry;
    }
    return nil;
}

- (void)emitStatusCommand:(NSString *)command statusItemId:(uint32_t)statusItemId {
    if (command.length == 0) return;
    const char *bytes = command.UTF8String;
    [self emitEvent:(native_sdk_appkit_event_t){
        .kind = NATIVE_SDK_APPKIT_EVENT_TRAY_COMMAND,
        .window_id = 1,
        .command_name = bytes,
        .command_name_len = [command lengthOfBytesUsingEncoding:NSUTF8StringEncoding],
        .status_item_id = statusItemId,
    }];
}

- (void)menuWillOpen:(NSMenu *)menu {
    NativeSdkChromiumStatusItemEntry *entry = [self statusEntryForMenu:menu];
    if (!entry) return;
    [self emitStatusCommand:entry.openCommand statusItemId:entry.identifier];
}

- (void)statusItemActivated:(id)sender {
    NSStatusBarButton *button = [sender isKindOfClass:[NSStatusBarButton class]] ? sender : nil;
    NativeSdkChromiumStatusItemEntry *entry = button ? [self statusEntryForId:(uint32_t)button.tag] : nil;
    if (!entry) return;
    if ((NSEvent.modifierFlags & NSEventModifierFlagOption) != 0 && entry.alternateActivationCommand.length > 0) {
        [self emitStatusCommand:entry.alternateActivationCommand statusItemId:entry.identifier];
        return;
    }
    [self emitStatusCommand:entry.activationCommand statusItemId:entry.identifier];
    if (entry.menu) [entry.item popUpStatusItemMenu:entry.menu];
}

@end

namespace {

static NSArray<NSString *> *NativeSdkPolicyListFromBytes(const char *bytes, size_t len, NSArray<NSString *> *fallback) {
    if (!bytes || len == 0) return fallback ?: @[];
    NSString *joined = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
    if (joined.length == 0) return fallback ?: @[];
    NSMutableArray<NSString *> *values = [[NSMutableArray alloc] init];
    for (NSString *part in [joined componentsSeparatedByString:@"\n"]) {
        NSString *trimmed = [part stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (trimmed.length > 0) [values addObject:trimmed];
    }
    return values.count > 0 ? values : (fallback ?: @[]);
}

static NSString *NativeSdkOriginForURL(NSURL *url) {
    if (!url) return @"";
    NSString *scheme = url.scheme.lowercaseString ?: @"";
    if (scheme.length == 0 || [scheme isEqualToString:@"about"]) return @"zero://inline";
    if ([scheme isEqualToString:@"file"]) return @"file://local";
    NSString *host = url.host ?: @"";
    if (host.length == 0) return [NSString stringWithFormat:@"%@://local", scheme];
    NSNumber *port = url.port;
    if (port) return [NSString stringWithFormat:@"%@://%@:%@", scheme, host, port];
    return [NSString stringWithFormat:@"%@://%@", scheme, host];
}

static NSString *NativeSdkShortcutKeyForEvent(NSEvent *event) {
    NSString *characters = event.charactersIgnoringModifiers ?: @"";
    if (characters.length == 0) return @"";
    unichar ch = [characters characterAtIndex:0];
    switch (ch) {
        case NSUpArrowFunctionKey: return @"arrowup";
        case NSDownArrowFunctionKey: return @"arrowdown";
        case NSLeftArrowFunctionKey: return @"arrowleft";
        case NSRightArrowFunctionKey: return @"arrowright";
        case NSDeleteFunctionKey: return @"delete";
        case NSHomeFunctionKey: return @"home";
        case NSEndFunctionKey: return @"end";
        case NSPageUpFunctionKey: return @"pageup";
        case NSPageDownFunctionKey: return @"pagedown";
        case NSInsertFunctionKey: return @"insert";
        case NSF1FunctionKey: return @"f1";
        case NSF2FunctionKey: return @"f2";
        case NSF3FunctionKey: return @"f3";
        case NSF4FunctionKey: return @"f4";
        case NSF5FunctionKey: return @"f5";
        case NSF6FunctionKey: return @"f6";
        case NSF7FunctionKey: return @"f7";
        case NSF8FunctionKey: return @"f8";
        case NSF9FunctionKey: return @"f9";
        case NSF10FunctionKey: return @"f10";
        case NSF11FunctionKey: return @"f11";
        case NSF12FunctionKey: return @"f12";
        case 0x1b: return @"escape";
        case '\r': return @"enter";
        case '\t': return @"tab";
        case NSBackTabCharacter: return @"tab";
        case ' ': return @"space";
        case 0x7f: return @"backspace";
        case '!': return @"1";
        case '@': return @"2";
        case '#': return @"3";
        case '$': return @"4";
        case '%': return @"5";
        case '^': return @"6";
        case '&': return @"7";
        case '*': return @"8";
        case '(': return @"9";
        case ')': return @"0";
        case '+': return @"=";
        case '_': return @"-";
        case '<': return @",";
        case '>': return @".";
        case '?': return @"/";
        case ':': return @";";
        case '"': return @"'";
        case '{': return @"[";
        case '}': return @"]";
        case '|': return @"\\";
        case '~': return @"`";
        default: return characters.lowercaseString;
    }
}

static BOOL NativeSdkShortcutUsesImplicitShift(NSString *key, NSEvent *event) {
    if ((event.modifierFlags & NSEventModifierFlagShift) == 0) return NO;
    if (key.length != 1) return NO;
    unichar ch = [key characterAtIndex:0];
    return (ch >= '0' && ch <= '9') ||
        ch == '=' || ch == '-' || ch == ',' ||
        ch == '.' || ch == '/' || ch == ';' || ch == '\'' ||
        ch == '[' || ch == ']' || ch == '\\' || ch == '`';
}

static BOOL NativeSdkShortcutModifiersMatch(uint32_t shortcutModifiers, NSEventModifierFlags eventModifiers, BOOL allowImplicitShift) {
    NSEventModifierFlags flags = eventModifiers & NSEventModifierFlagDeviceIndependentFlagsMask;
    BOOL needsCommand = (shortcutModifiers & NativeSdkShortcutModifierCommand) != 0 || (shortcutModifiers & NativeSdkShortcutModifierPrimary) != 0;
    BOOL needsControl = (shortcutModifiers & NativeSdkShortcutModifierControl) != 0;
    BOOL needsOption = (shortcutModifiers & NativeSdkShortcutModifierOption) != 0;
    BOOL needsShift = (shortcutModifiers & NativeSdkShortcutModifierShift) != 0;
    BOOL hasCommand = (flags & NSEventModifierFlagCommand) != 0;
    BOOL hasControl = (flags & NSEventModifierFlagControl) != 0;
    BOOL hasOption = (flags & NSEventModifierFlagOption) != 0;
    BOOL hasShift = (flags & NSEventModifierFlagShift) != 0;
    BOOL shiftMatches = needsShift ? hasShift : (!hasShift || allowImplicitShift);
    return hasCommand == needsCommand && hasControl == needsControl && hasOption == needsOption && shiftMatches;
}

static BOOL NativeSdkWildcardPrefixHasPath(NSString *prefix) {
    NSURLComponents *components = [NSURLComponents componentsWithString:prefix ?: @""];
    return components.scheme.length > 0 && components.host.length > 0 && components.percentEncodedPath.length > 0;
}

static BOOL NativeSdkPolicyListMatches(NSArray<NSString *> *values, NSURL *url) {
    NSString *origin = NativeSdkOriginForURL(url);
    NSString *absolute = url.absoluteString ?: @"";
    for (NSString *value in values) {
        if ([value isEqualToString:@"*"]) return YES;
        if ([value isEqualToString:origin] || [value isEqualToString:absolute]) return YES;
        if ([value hasSuffix:@"*"]) {
            NSString *prefix = [value substringToIndex:value.length - 1];
            if (NativeSdkWildcardPrefixHasPath(prefix) && [absolute hasPrefix:prefix]) return YES;
        }
    }
    return NO;
}

/* security.navigation.external_links.allowed_urls against a URL a page
 * navigates to or asks a new window for, by the rules in
 * ../external_url_policy.h: "*" is every http(s) URL, other schemes only
 * when an entry names them. An entry that is exactly an http(s) URL's
 * origin, such as https://example.com, also allows the URL, as it always
 * has for page links (app code's openExternalUrl matches it exactly). */
static BOOL NativeSdkExternalURLListMatches(NSArray<NSString *> *values, NSURL *url) {
    NSString *absolute = url.absoluteString ?: @"";
    const char *absoluteBytes = absolute.UTF8String ?: "";
    const size_t absoluteLength = [absolute lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    const BOOL web = native_sdk_url_is_web(absoluteBytes, absoluteLength) != 0;
    NSString *origin = web ? NativeSdkOriginForURL(url) : nil;
    for (NSString *value in values) {
        const char *entry = value.UTF8String ?: "";
        if (native_sdk_external_url_entry_matches(entry, [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding], absoluteBytes, absoluteLength)) return YES;
        if (origin && [value isEqualToString:origin]) return YES;
    }
    return NO;
}


void NativeSdkCefClient::OnDraggableRegionsChanged(CefRefPtr<CefBrowser> browser,
    CefRefPtr<CefFrame> frame, const std::vector<CefDraggableRegion>& regions) {
    (void)browser;
    if (!window_drag_regions_ || !frame || !frame->IsMain()) return;
    // Empty updates revoke the last region; caches never span navigation.
    window_drag_regions_cache_ = regions;
}

bool NativeSdkCefClient::HandleWindowDragPress(CefRefPtr<CefBrowser> browser, NSEvent *event) {
    if (!window_drag_regions_ || !browser || event.type != NSEventTypeLeftMouseDown ||
        window_drag_regions_cache_.empty()) return false;
    NSView *view = (__bridge NSView *)browser->GetHost()->GetWindowHandle();
    NSWindow *window = view.window;
    if (!view || !window || window != event.window || !window.visible) return false;
    NSView *hit = [window.contentView hitTest:[window.contentView convertPoint:event.locationInWindow fromView:nil]];
    if (!hit || (hit != view && ![hit isDescendantOf:view])) return false;
    NSPoint point = [view convertPoint:event.locationInWindow fromView:nil];
    if (!view.isFlipped) point.y = NSHeight(view.bounds) - point.y;
    bool draggable = false;
    for (const CefDraggableRegion &region : window_drag_regions_cache_) {
        const CefRect &r = region.bounds;
        if (point.x < r.x || point.y < r.y || point.x >= r.x+r.width || point.y >= r.y+r.height) continue;
        if (!region.draggable) return false;
        draggable = true;
    }
    if (!draggable) return false;
    if ((event.clickCount % 2) == 0) {
        NSString *action = [[NSUserDefaults standardUserDefaults] stringForKey:@"AppleActionOnDoubleClick"] ?: @"Maximize";
        if ([action isEqualToString:@"Minimize"]) [window performMiniaturize:nil];
        else if (![action isEqualToString:@"None"]) [window performZoom:nil];
    } else [window performWindowDragWithEvent:event];
    return true;
}

static NSString *CefText(const CefString& value) {
    return [NSString stringWithUTF8String:value.ToString().c_str()] ?: @"";
}

// A file: security origin alone identifies no app. Bind it to the SDK's
// actual main document and check its logical origin against the manifest.
static NSString *PermissionRequester(NativeSdkChromiumHost *host, NSURL *page, NSURL *origin) {
    if (page.isFileURL && origin.isFileURL && [host isInternalURL:page windowId:1]) {
        NSString *logical = host.bridgeOrigins[@1];
        if (!logical.length || !NativeSdkPolicyListMatches(host.allowedNavigationOrigins, [NSURL URLWithString:logical])) return nil;
        return host.displayName.length ? host.displayName : host.appName;
    }
    if (![@[@"http", @"https"] containsObject:page.scheme] || !page.host.length ||
        ![NativeSdkOriginForURL(page) isEqual:NativeSdkOriginForURL(origin)] || ![host allowsNavigationURL:page windowId:1 policy:nullptr]) return nil;
    return NativeSdkOriginForURL(page);
}

void NativeSdkCefClient::RequestPermission(CefRefPtr<CefBrowser> browser, NSNumber *promptId,
                                          const CefString& origin, uint32_t types, void (^reply)(cef_permission_request_result_t)) {
    using namespace NativeSdkCefPolicy;
    NSWindow *window = host_.windows[@(window_id_)];
    CefRefPtr<CefFrame> frame = browser->GetMainFrame();
    Answer answer = host_.permissions.answer(types);
    if (answer == Deny || !primaryView(window_id_, !webview_key_.empty()) || !window ||
        !frame || !frame->IsValid() || host_.didShutdown || host_.stopRequested) {
        reply(CEF_PERMISSION_RESULT_DENY);
        return;
    }
    NSString *page = CefText(frame->GetURL());
    NSString *requester = PermissionRequester(host_, [NSURL URLWithString:page], [NSURL URLWithString:CefText(origin)]);
    if (!requester) {
        reply(CEF_PERMISSION_RESULT_DENY);
        return;
    }
    NativeSdkCefPermission *request = [NativeSdkCefPermission new];
    request.promptId = promptId;
    [prompts_ addObject:request];
    __weak NativeSdkCefPermission *weakRequest = request;
    NSMutableSet *prompts = prompts_;
    request.reply = ^(cef_permission_request_result_t result) {
        [prompts removeObject:weakRequest];
        reply(result);
    };
    if (answer == Allow) {
        [request authorizeDevices:types];
        return;
    }
    BOOL zh = [NSLocale.preferredLanguages.firstObject hasPrefix:@"zh"];
    NSMutableArray *names = [NSMutableArray array];
    if (types & CEF_PERMISSION_TYPE_CAMERA_STREAM) [names addObject:zh ? @"摄像头" : @"camera"];
    if (types & CEF_PERMISSION_TYPE_MIC_STREAM) [names addObject:zh ? @"麦克风" : @"microphone"];
    if (types & CEF_PERMISSION_TYPE_GEOLOCATION) [names addObject:zh ? @"位置" : @"location"];
    if (types & CEF_PERMISSION_TYPE_NOTIFICATIONS) [names addObject:zh ? @"通知" : @"notifications"];
    if (types & CEF_PERMISSION_TYPE_CLIPBOARD) [names addObject:zh ? @"读取剪贴板" : @"clipboard read access"];
    NSAlert *alert = [NSAlert new];
    alert.messageText = zh ? [NSString stringWithFormat:@"允许 %@ 请求的权限吗？", requester]
                           : [NSString stringWithFormat:@"Allow access for %@?", requester];
    alert.informativeText = [names componentsJoinedByString:zh ? @"、" : @", "];
    [alert addButtonWithTitle:zh ? @"不允许" : @"Deny"];
    [alert addButtonWithTitle:zh ? @"允许" : @"Allow"];
    alert.buttons.firstObject.keyEquivalent = @"\e";
    request.alert = alert;
    request.sheetParent = NativeSdkSheetParent(window);
    void (^done)(NSModalResponse) = ^(NSModalResponse response) {
        if (!request.reply) return;
        request.alert = nil;
        request.sheetParent = nil;
        if (response == NSAlertSecondButtonReturn) [request authorizeDevices:types];
        else [request finish:response == NSAlertFirstButtonReturn ? CEF_PERMISSION_RESULT_DENY : CEF_PERMISSION_RESULT_DISMISS];
    };
    if (request.sheetParent) {
        [alert beginSheetModalForWindow:request.sheetParent completionHandler:done];
    } else {
        // Match AppKit's parentless alerts. Navigation or shutdown can
        // dismiss the request before the modal loop starts.
        NativeSdkNextModalTurn(^{
            if (request.reply) done([alert runModal]);
        });
    }
}

bool NativeSdkCefClient::OnRequestMediaAccessPermission(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
        const CefString& origin, uint32_t media, CefRefPtr<CefMediaAccessCallback> callback) {
    uint32_t types = frame && frame->IsMain() ? NativeSdkCefPolicy::mediaTypes(media) : 0;
    RequestPermission(browser, nil, origin, types, ^(cef_permission_request_result_t result) {
        if (result == CEF_PERMISSION_RESULT_ACCEPT) callback->Continue(media);
        else callback->Cancel();
    });
    return true;
}

bool NativeSdkCefClient::OnShowPermissionPrompt(CefRefPtr<CefBrowser> browser, uint64_t promptId,
        const CefString& origin, uint32_t types, CefRefPtr<CefPermissionPromptCallback> callback) {
    // This gate only lets Chromium deliver the individual items. Each
    // destination and URL still goes through the normal download policy.
    if (types == CEF_PERMISSION_TYPE_MULTIPLE_DOWNLOADS) {
        callback->Continue(NativeSdkCefPolicy::multipleDownloads(host_.downloadPolicy));
        return true;
    }
    RequestPermission(browser, @(promptId), origin, types, ^(cef_permission_request_result_t result) {
        callback->Continue(result);
    });
    return true;
}

void NativeSdkCefClient::OnDismissPermissionPrompt(CefRefPtr<CefBrowser>, uint64_t promptId, cef_permission_request_result_t) {
    for (NativeSdkCefPermission *request in prompts_.allObjects) {
        if (![request.promptId isEqual:@(promptId)]) continue;
        [prompts_ removeObject:request];
        request.reply = nil; // Chromium already dismissed this continuation.
        [request finish:CEF_PERMISSION_RESULT_DISMISS];
    }
}

void NativeSdkCefClient::CancelPermissions() {
    for (NativeSdkCefPermission *request in prompts_.allObjects) [request finish:CEF_PERMISSION_RESULT_DISMISS];
}

// The current entry's neighbors. CefBrowser::CanGoBack and CanGoForward are
// copies that can lag behind while the page still loads its resources.
class NativeSdkCefHistory final : public CefNavigationEntryVisitor {
public:
    static CefRefPtr<NativeSdkCefHistory> Read(CefRefPtr<CefBrowser> browser) {
        CefRefPtr<NativeSdkCefHistory> history = new NativeSdkCefHistory();
        browser->GetHost()->GetNavigationEntries(history, true);
        return history;
    }
    bool Visit(CefRefPtr<CefNavigationEntry>, bool, int index, int total) override {
        back = index > 0;
        forward = index + 1 < total;
        return false;
    }
    bool back = false;
    bool forward = false;

private:
    IMPLEMENT_REFCOUNTING(NativeSdkCefHistory);
};

void NativeSdkCefClient::ReportNavigation(CefRefPtr<CefBrowser> browser) {
    if (webview_key_.empty() || host_.didShutdown) return;
    NSString *key = [NSString stringWithUTF8String:webview_key_.c_str()];
    if (![host_ webViewGeneration:webview_generation_ matchesKey:key] || [host_.closingWebViewKeys containsObject:key]) return;
    const auto history = NativeSdkCefHistory::Read(browser);
    std::string label = WebViewLabel();
    [host_ emitEvent:(native_sdk_appkit_event_t){
        .kind = NATIVE_SDK_APPKIT_EVENT_WEBVIEW_NAVIGATION,
        .window_id = window_id_, .view_label = label.c_str(), .view_label_len = label.size(),
        .webview_url = reported_url_.c_str(), .webview_url_len = reported_url_.size(),
        .can_go_back = history->back, .can_go_forward = history->forward,
        .webview_loading = loading_,
        .webview_title = title_.c_str(), .webview_title_len = title_.size(),
        .webview_error_reason = load_error_,
        .webview_error_url = failed_url_.c_str(), .webview_error_url_len = failed_url_.size(),
    }];
}

void NativeSdkCefClient::OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString&) {
    if (webview_key_.empty() || provisional_ || load_error_ || !HasCommittedPage()) return;
    // OnTitleChange substitutes a formatted URL when the page has no title.
    auto entry = browser->GetHost()->GetVisibleNavigationEntry();
    if (!entry || entry->GetURL().ToString() != reported_url_) return;
    title_ = entry->GetTitle().ToString();
    ReportNavigation(browser);
}

// Same-document changes skip OnLoadStart. Wait one UI turn for history
// flags, without waiting for the document's resources.
void NativeSdkCefClient::OnAddressChange(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, const CefString& url) {
    if (!frame->IsMain() || webview_key_.empty() || load_error_ || provisional_ || !HasCommittedPage()) return;
    CefRefPtr<NativeSdkCefClient> client(this);
    const auto address = url.ToString();
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!browser->IsValid() || client->load_error_ || client->provisional_) return;
        auto main = browser->GetMainFrame();
        if (!main || main->GetURL().ToString() != address) return;
        client->reported_url_ = address;
        auto entry = browser->GetHost()->GetVisibleNavigationEntry();
        if (entry && entry->GetURL().ToString() == address) client->title_ = entry->GetTitle().ToString();
        client->ReportNavigation(browser);
    });
}

void NativeSdkCefClient::OnLoadingStateChange(CefRefPtr<CefBrowser> browser, bool loading, bool, bool) {
    if (webview_key_.empty() || loading) return;
    provisional_ = false;
    loading_ = false;
    ReportNavigation(browser);
}

void NativeSdkCefClient::OnLoadStart(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, TransitionType) {
    if (!frame->IsMain()) return;
    if (!webview_key_.empty() && !load_error_) {
        provisional_ = false;
        reported_url_ = frame->GetURL().ToString();
        title_.clear();
        ReportNavigation(browser);
    }
    CancelPermissions();
    // Chromium persists ACCEPT and DENY in the shared profile and skips
    // OnShowPermissionPrompt on a subsequent visit. Re-evaluate the current
    // manifest for every document, without clearing cookies or other sites.
    if (!NativeSdkCefPolicy::primaryView(window_id_, !webview_key_.empty())) return;
    NSString *origin = NativeSdkCefPolicy::permissionOrigin([NSURL URLWithString:CefText(frame->GetURL())]);
    if (!origin.length) return;
    CefString url(origin.UTF8String);
    auto context = browser->GetHost()->GetRequestContext();
    for (auto type : {CEF_CONTENT_SETTING_TYPE_GEOLOCATION, CEF_CONTENT_SETTING_TYPE_NOTIFICATIONS,
                      CEF_CONTENT_SETTING_TYPE_CLIPBOARD_READ_WRITE, CEF_CONTENT_SETTING_TYPE_AUTOMATIC_DOWNLOADS}) {
        context->SetContentSetting(url, url, type, CEF_CONTENT_SETTING_VALUE_DEFAULT);
    }
}

static BOOL DownloadAllowed(NativeSdkChromiumHost *host, uint64_t windowId, const std::string& label, const CefString& value) {
    NSString *text = CefText(value);
    const auto *policy = native_sdk_webview_policy(host.webViewPolicies, label.c_str());
    if ([text hasPrefix:@"data:"]) return YES;
    if (policy) return [host allowsNavigationURL:[NSURL URLWithString:text] windowId:windowId policy:policy];
    if ([text hasPrefix:@"blob:"]) {
        // Chromium uses file: origins for inline and bundled documents.
        text = [text substringFromIndex:5];
        if ([text hasPrefix:@"file:"] || [text hasPrefix:@"null/"]) {
            return YES; // Blob access is scoped to the creator by Chromium.
        }
    }
    NSURL *url = [NSURL URLWithString:text];
    return url.scheme.length && [host allowsNavigationURL:url windowId:windowId policy:nullptr];
}

bool NativeSdkCefClient::CanDownload(CefRefPtr<CefBrowser>, const CefString& url, const CefString&) {
    // A manifest denial still needs an item id for its cancelled event.
    return DownloadAllowed(host_, window_id_, WebViewLabel(), url);
}

bool NativeSdkCefClient::OnBeforeDownload(CefRefPtr<CefBrowser>, CefRefPtr<CefDownloadItem> item,
        const CefString& suggestion, CefRefPtr<CefBeforeDownloadCallback> callback) {
    uint32_t identifier = item->GetId();
    NativeSdkCefDownload *entry = [NativeSdkCefDownload new];
    entry.host = host_;
    entry.identifier = identifier;
    entry.browserId = browser_id_;
    entry.windowId = window_id_;
    entry.label = [NSString stringWithUTF8String:WebViewLabel().c_str()];
    entry.url = NativeSdkCefPolicy::reportedURL(CefText(item->GetOriginalUrl()));
    entry.choose = callback;
    entry.transfer = pending_downloads_[identifier];
    pending_downloads_.erase(identifier);
    host_.downloads[@(identifier)] = entry;
    if (!DownloadAllowed(host_, window_id_, WebViewLabel(), item->GetURL()) || host_.stopRequested || host_.didShutdown) {
        [entry end:DownloadCancelled];
        return false;
    }
    [entry beginWithName:NativeSdkCefPolicy::fileName(CefText(suggestion))];
    return true;
}

void NativeSdkCefClient::OnDownloadUpdated(CefRefPtr<CefBrowser>, CefRefPtr<CefDownloadItem> item,
        CefRefPtr<CefDownloadItemCallback> callback) {
    uint32_t identifier = item->GetId();
    NativeSdkCefDownload *entry = host_.downloads[@(identifier)];
    if (item->IsInProgress()) {
        // CEF can deliver the cancellation handle before OnBeforeDownload.
        if (entry) entry.transfer = callback;
        else pending_downloads_[identifier] = callback;
        return;
    }
    pending_downloads_.erase(identifier);
    entry.transfer = nullptr;
    [entry end:item->IsComplete() ? DownloadCompleted : item->IsCanceled() ? DownloadCancelled : DownloadFailed];
}

void NativeSdkCefClient::CancelPageRequests() {
    CancelPermissions();
    auto pending = std::move(pending_downloads_);
    for (auto &pair : pending) pair.second->Cancel();
    for (NativeSdkCefDownload *entry in host_.downloads.allValues) {
        if (entry.browserId == browser_id_)
            [entry end:DownloadCancelled];
    }
}

void NativeSdkCefClient::OnAfterCreated(CefRefPtr<CefBrowser> browser) {
    browser_id_ = browser->GetIdentifier();
    if (!webview_key_.empty()) {
        NSString *key = [[NSString alloc] initWithBytes:webview_key_.data() length:webview_key_.size() encoding:NSUTF8StringEncoding];
        [host_ setWebViewBrowser:browser key:key ?: @"" generation:webview_generation_];
        return;
    }
    [host_ setBrowser:browser windowId:window_id_];
}

void NativeSdkCefClient::OnBeforeClose(CefRefPtr<CefBrowser> browser) {
    CancelPageRequests();
    window_drag_regions_cache_.clear();
    (void)browser;
    if (webview_key_.empty()) return;
    NSString *key = [[NSString alloc] initWithBytes:webview_key_.data() length:webview_key_.size() encoding:NSUTF8StringEncoding];
    [host_ cleanupClosedWebViewWithKey:key ?: @"" generation:webview_generation_];
}

void NativeSdkCefClient::OnRenderProcessTerminated(CefRefPtr<CefBrowser> browser, TerminationStatus status, int error_code, const CefString&) {
    if (loading_) {
        loading_ = provisional_ = false;
        ReportNavigation(browser);
    }
    // Downloads belong to the browser process and survive a renderer restart.
    CancelPermissions();
    native_sdk_process_gone_reason_t reason;
    switch (status) {
        case TS_PROCESS_CRASHED:
        case TS_ABNORMAL_TERMINATION:
        case TS_INTEGRITY_FAILURE: reason = NATIVE_SDK_PROCESS_CRASHED; break;
        case TS_PROCESS_WAS_KILLED: reason = NATIVE_SDK_PROCESS_KILLED; break;
        case TS_PROCESS_OOM: reason = NATIVE_SDK_PROCESS_OUT_OF_MEMORY; break;
        case TS_LAUNCH_FAILED: reason = NATIVE_SDK_PROCESS_LAUNCH_FAILED; break;
        default: reason = NATIVE_SDK_PROCESS_UNKNOWN; break;
    }
    NativeSdkChromiumHost *host = host_;
    uint64_t windowId = window_id_, generation = webview_generation_;
    NSString *label = [NSString stringWithUTF8String:WebViewLabel().c_str()];
    NSString *key = [host webViewKeyForWindow:windowId label:label];
    bool main = webview_key_.empty();
    uint64_t timestamp = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (host.didShutdown || host.stopRequested || !host.webviewDeclaredURLs[key]) return;
        if (main) {
            if (!host.browsers) return;
            auto it = host.browsers->find(windowId);
            if (it == host.browsers->end() || !it->second || !it->second->IsSame(browser)) return;
        } else if (![host webViewGeneration:generation matchesKey:key] || [host.closingWebViewKeys containsObject:key]) return;
        [host emitEvent:(native_sdk_appkit_event_t){
            .kind = NATIVE_SDK_APPKIT_EVENT_WEBVIEW_PROCESS_GONE,
            .window_id = windowId, .view_label = label.UTF8String, .view_label_len = strlen(label.UTF8String),
            .timestamp_ns = timestamp, .process_gone_reason = reason, .has_process_code = 1, .process_code = error_code,
        }];
    });
}

void NativeSdkCefClient::OnGotFocus(CefRefPtr<CefBrowser> browser) {
    (void)browser;
    if (!host_) return;
    if (!webview_key_.empty()) {
        NSString *key = [[NSString alloc] initWithBytes:webview_key_.data() length:webview_key_.size() encoding:NSUTF8StringEncoding];
        if (![host_ webViewGeneration:webview_generation_ matchesKey:key ?: @""]) return;
    }
    const std::string label = WebViewLabel();
    NSString *labelString = [[NSString alloc] initWithBytes:label.data() length:label.size() encoding:NSUTF8StringEncoding];
    [host_ emitViewFocusedForWindowId:window_id_ label:labelString ?: @""];
}

static int NativeSdkCefLoadError(cef_errorcode_t error) {
    if (error <= ERR_CERT_COMMON_NAME_INVALID && error > ERR_CERT_END) return NATIVE_SDK_WEBVIEW_ERROR_CERTIFICATE;
    switch (error) {
        case ERR_NAME_NOT_RESOLVED:
        case ERR_NAME_RESOLUTION_FAILED: return NATIVE_SDK_WEBVIEW_ERROR_HOST_NOT_FOUND;
        case ERR_TIMED_OUT:
        case ERR_DNS_TIMED_OUT:
        case ERR_CONNECTION_TIMED_OUT: return NATIVE_SDK_WEBVIEW_ERROR_TIMEOUT;
        case ERR_INTERNET_DISCONNECTED:
        case ERR_NETWORK_CHANGED:
        case ERR_CONNECTION_RESET:
        case ERR_CONNECTION_CLOSED:
        case ERR_CONNECTION_REFUSED:
        case ERR_CONNECTION_ABORTED:
        case ERR_CONNECTION_FAILED:
        case ERR_EMPTY_RESPONSE:
        case ERR_ADDRESS_UNREACHABLE: return NATIVE_SDK_WEBVIEW_ERROR_NETWORK;
        default: return NATIVE_SDK_WEBVIEW_ERROR_OTHER;
    }
}

void NativeSdkCefClient::OnLoadError(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, ErrorCode errorCode, const CefString& errorText, const CefString& failedUrl) {
    (void)errorText;
    // Downloads, HTTP 204, policy denials, stop and replacement all abort.
    if (frame && frame->IsMain() && provisional_ && errorCode != ERR_ABORTED) {
        loading_ = provisional_ = false;
        load_error_ = NativeSdkCefLoadError(errorCode);
        failed_url_ = failedUrl.ToString();
        ReportNavigation(browser);
    }
    if (!frame || !frame->IsMain() || errorCode != ERR_FILE_NOT_FOUND) return;
    NSString *fallback = [host_ fallbackURLForWindowId:window_id_];
    if (fallback.length == 0) return;
    std::string failed = failedUrl.ToString();
    NSString *failedString = [[NSString alloc] initWithBytes:failed.data() length:failed.size() encoding:NSUTF8StringEncoding] ?: @"";
    if ([failedString isEqualToString:fallback]) return;
    frame->LoadURL(std::string(fallback.UTF8String));
}

bool NativeSdkCefClient::OnBeforeBrowse(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, CefRefPtr<CefRequest> request, bool user_gesture, bool is_redirect) {
    (void)user_gesture;
    if (frame && !frame->IsMain()) return false;
    window_drag_regions_cache_.clear();
    std::string url = request ? request->GetURL().ToString() : std::string();
    NSString *urlString = [[NSString alloc] initWithBytes:url.data() length:url.size() encoding:NSUTF8StringEncoding] ?: @"";
    NSURL *nsURL = [NSURL URLWithString:urlString];
    if ([host_ allowsNavigationURL:nsURL windowId:window_id_ policy:native_sdk_webview_policy(host_.webViewPolicies, WebViewLabel().c_str())]) {
        // Includes Chromium retrying a failed page when connectivity returns.
        if (!webview_key_.empty() && !is_redirect) {
            loading_ = provisional_ = true;
            load_error_ = 0;
            failed_url_.clear();
            ReportNavigation(browser);
        }
        return false;
    }
    if ([host_ openExternalURLIfAllowed:nsURL]) return true;
    return true;
}

/* Chromium would otherwise open a popup browser of its own, sharing this
 * client and window. Cancelling it opens nothing; window.open returns null.
 * A link opened with a modifier key or the middle button doesn't come here:
 * without OnOpenURLFromTab it navigates in place, under OnBeforeBrowse. */
bool NativeSdkCefClient::OnBeforePopup(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int popup_id, const CefString& target_url, const CefString& target_frame_name, WindowOpenDisposition target_disposition, bool user_gesture, const CefPopupFeatures& popupFeatures, CefWindowInfo& windowInfo, CefRefPtr<CefClient>& client, CefBrowserSettings& settings, CefRefPtr<CefDictionaryValue>& extra_info, bool* no_javascript_access) {
    (void)browser;
    (void)frame;
    (void)popup_id;
    (void)target_frame_name;
    (void)target_disposition;
    (void)popupFeatures;
    (void)windowInfo;
    (void)client;
    (void)settings;
    (void)extra_info;
    (void)no_javascript_access;
    if (host_.didShutdown) return true;
    std::string url = target_url.ToString();
    NSString *urlString = [[NSString alloc] initWithBytes:url.data() length:url.size() encoding:NSUTF8StringEncoding] ?: @"";
    NSURL *target = urlString.length ? [NSURL URLWithString:urlString] : nil;
    std::string label = WebViewLabel();
    const auto *policy = native_sdk_webview_policy(host_.webViewPolicies, label.c_str());
    [host_ refuseNewWindowForURL:target windowId:window_id_ policy:policy];
    if (user_gesture && policy && native_sdk_webview_http_url(url.c_str()) &&
        [host_ webViewGeneration:webview_generation_ matchesKey:[NSString stringWithUTF8String:webview_key_.c_str()]] &&
        [host_ allowsNavigationURL:target windowId:window_id_ policy:policy]) {
        [host_ emitEvent:(native_sdk_appkit_event_t){
            .kind = NATIVE_SDK_APPKIT_EVENT_WEBVIEW_NEW_WINDOW,
            .window_id = window_id_, .view_label = label.c_str(), .view_label_len = label.size(),
            .webview_url = url.c_str(), .webview_url_len = url.size(),
        }];
    }
    return true;
}

bool NativeSdkCefClient::OnProcessMessageReceived(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, CefProcessId source_process, CefRefPtr<CefProcessMessage> message) {
    (void)browser;
    (void)source_process;
    if (message->GetName() != kBridgeMessageName) return false;
    if (!bridge_enabled_) return true;

    std::string payload = message->GetArgumentList()->GetString(0);
    std::string source_url = frame ? frame->GetURL().ToString() : std::string();
    std::string label = WebViewLabel();
    NSString *payloadString = [[NSString alloc] initWithBytes:payload.data() length:payload.size() encoding:NSUTF8StringEncoding] ?: @"{}";
    NSString *sourceURLString = [[NSString alloc] initWithBytes:source_url.data() length:source_url.size() encoding:NSUTF8StringEncoding] ?: @"";
    NSString *labelString = [[NSString alloc] initWithBytes:label.data() length:label.size() encoding:NSUTF8StringEncoding] ?: @"main";
    NSString *originString = [host_ bridgeOriginForWindowId:window_id_ webViewLabel:labelString sourceURL:sourceURLString];
    [host_ receiveBridgePayload:payloadString origin:originString windowId:window_id_ webViewLabel:labelString];
    return true;
}

} // namespace

static void NativeSdkApplyHiddenInsetTitlebar(NSWindow *window, int titlebar_style, NativeSdkChromiumWindowDelegate *delegate) {
    if (!window || (titlebar_style != 1 && titlebar_style != 2)) return;
    window.styleMask |= NSWindowStyleMaskFullSizeContentView;
    window.titlebarAppearsTransparent = YES;
    window.titleVisibility = NSWindowTitleHidden;
    if (titlebar_style == 2) {
        // hidden_inset_tall: an empty borderless toolbar switches the
        // titlebar to the unified-toolbar height and the system centers
        // the traffic lights in it (same trick as the AppKit host).
        NSToolbar *toolbar = [[NSToolbar alloc] initWithIdentifier:@"native-sdk-tall-titlebar"];
        toolbar.allowsUserCustomization = NO;
        window.toolbar = toolbar;
        window.toolbarStyle = NSWindowToolbarStyleUnified;
        window.titlebarSeparatorStyle = NSTitlebarSeparatorStyleNone;
        if (delegate && !delegate.observesContentLayout) {
            // Chrome re-query timing rides the settled contentLayoutRect
            // (see the delegate's observeValueForKeyPath:).
            delegate.observesContentLayout = YES;
            [window addObserver:delegate forKeyPath:@"contentLayoutRect" options:0 context:NULL];
        }
    }
}

static void NativeSdkApplyOverlayWindowFlags(NativeSdkChromiumHost *host, uint64_t window_id, uint32_t window_flags) {
    NSWindow *window = host.windows[@(window_id)];
    if (!window) return;
    if ((window_flags & (1u << 1)) != 0) window.level = NSFloatingWindowLevel;
    if ((window_flags & (1u << 2)) != 0) window.ignoresMouseEvents = YES;
    if ((window_flags & (1u << 3)) != 0) [host.passiveShowWindows addObject:@(window_id)];
    if ((window_flags & (1u << 4)) != 0) {
        NSWindowCollectionBehavior behavior = window.collectionBehavior;
        behavior &= ~(NSWindowCollectionBehaviorFullScreenPrimary | NSWindowCollectionBehaviorFullScreenAuxiliary);
        window.collectionBehavior = behavior | NSWindowCollectionBehaviorFullScreenNone;
        [window standardWindowButton:NSWindowZoomButton].enabled = NO;
    }
}

native_sdk_appkit_host_t *native_sdk_appkit_create(const char *app_name, size_t app_name_len, const char *display_name, size_t display_name_len, const char *version, size_t version_len, const char *about_description, size_t about_description_len, int has_web_content, int webview_inspection, int dock_visible, const char *window_title, size_t window_title_len, const char *bundle_id, size_t bundle_id_len, const char *icon_path, size_t icon_path_len, const char *window_label, size_t window_label_len, double x, double y, double width, double height, int restore_frame, int initial_placement, int restore_policy, int resizable, int titlebar_style, int show_policy, uint32_t window_flags) {
    @autoreleasepool {
        // A windowed CEF child cannot paint transparent pixels into its
        // parent NSWindow. Refuse instead of accepting a flag that leaves
        // the browser surface opaque; the Zig platform seam returns the
        // more specific UnsupportedWindowTransparency before this call.
        if ((window_flags & (1u << 0)) != 0) return nullptr;
        // Present-before-show is a canvas contract; the Chromium host
        // hosts webviews only (gpu-surface presents are unsupported on
        // this engine), so the policy is accepted for ABI parity and
        // windows show immediately — the web engine owns first paint.
        // Policy 2 is different: it is an explicit initially-hidden
        // lifecycle request and is honored below.
        // has_web_content is likewise ABI parity: this host always
        // hosts web content, and its menus already assume it.
        (void)has_web_content;
        (void)webview_inspection;
        NSString *bundleIdentifier = [[NSString alloc] initWithBytes:bundle_id length:bundle_id_len encoding:NSUTF8StringEncoding];
        (void)icon_path;
        (void)icon_path_len;
        (void)window_label;
        (void)window_label_len;
        NSString *appNameString = [[NSString alloc] initWithBytes:app_name length:app_name_len encoding:NSUTF8StringEncoding] ?: @"native-sdk";
        NSString *displayNameString = [[NSString alloc] initWithBytes:display_name length:display_name_len encoding:NSUTF8StringEncoding] ?: @"";
        NSString *versionString = [[NSString alloc] initWithBytes:version length:version_len encoding:NSUTF8StringEncoding] ?: @"";
        NSString *aboutDescriptionString = [[NSString alloc] initWithBytes:about_description length:about_description_len encoding:NSUTF8StringEncoding] ?: @"";
        NSString *titleString = [[NSString alloc] initWithBytes:window_title length:window_title_len encoding:NSUTF8StringEncoding] ?: appNameString;
        NativeSdkChromiumHost *host = [[NativeSdkChromiumHost alloc] initWithAppName:appNameString displayName:displayNameString version:versionString bundleIdentifier:bundleIdentifier aboutDescription:aboutDescriptionString dockVisible:(dock_visible != 0) title:titleString x:x y:y width:width height:height restoreFrame:(restore_frame != 0) initialPlacement:initial_placement restorePolicy:restore_policy titlebarStyle:titlebar_style];
        if (!resizable) {
            host.window.styleMask &= ~NSWindowStyleMaskResizable;
        }
        NativeSdkApplyOverlayWindowFlags(host, 1, window_flags);
        if (show_policy == 2) [host.policyHiddenWindows addObject:@1];
        return (__bridge_retained native_sdk_appkit_host_t *)host;
    }
}

void native_sdk_appkit_destroy(native_sdk_appkit_host_t *host) {
    if (!host) return;
    native_sdk_appkit_set_webview_security(host, nullptr, 0);
    CFBridgingRelease(host);
}

void native_sdk_appkit_set_web_profile(const char *path, size_t path_len, int isolated, const uint8_t *store_identifier) {
    /* CEF keys its profile by directory; the WKWebView store identifier
     * is unused here. The platform layer calls this before
     * native_sdk_appkit_create, which initializes CEF. */
    (void)isolated;
    (void)store_identifier;
    if (g_cef_initialized) return;
    @autoreleasepool {
        g_cef_profile_root = path && path_len > 0 ? [[NSString alloc] initWithBytes:path length:path_len encoding:NSUTF8StringEncoding] : nil;
    }
}

void native_sdk_appkit_configure_updates(native_sdk_appkit_host_t *host, const char *feed_url, size_t feed_url_len, const char *public_key, size_t public_key_len, int check_on_start, const char *target, size_t target_len, const char *channel, size_t channel_len) {
    if (!host) return;
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    @autoreleasepool {
        [object.updates configureFeedURL:feed_url length:feed_url_len publicKey:public_key length:public_key_len
                       checkOnStart:(check_on_start != 0) target:target length:target_len channel:channel length:channel_len];
        [object buildMenuBar];
    }
}

void native_sdk_appkit_set_webview_policies(native_sdk_appkit_host_t *host, int downloads, int camera, int microphone, int geolocation, int notifications, int clipboard_read) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    object.downloadPolicy = downloads;
    object.permissions = NativeSdkCefPolicy::Permissions{camera, microphone, geolocation, notifications, clipboard_read};
}

void native_sdk_appkit_set_webview_features(native_sdk_appkit_host_t *host, int zoom, int swipe_navigation) {
    /* The manifest's zoom and swipe settings are read by the system
     * WebView hosts; Chromium keeps its own behavior here. */
    (void)host;
    (void)zoom;
    (void)swipe_navigation;
}

int native_sdk_appkit_check_for_updates(native_sdk_appkit_host_t *host, int user_initiated) {
    if (!host) return 0;
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    return [object.updates checkForUpdatesUserInitiated:(user_initiated != 0)];
}

void native_sdk_appkit_set_open_urls_callback(native_sdk_appkit_host_t *host, native_sdk_open_urls_callback_t deliver) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    object.deliverOpenURLs = deliver;
}

void native_sdk_appkit_run(native_sdk_appkit_host_t *host, native_sdk_appkit_event_callback_t callback, void *context) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    [object runWithCallback:callback context:context];
}

void native_sdk_appkit_stop(native_sdk_appkit_host_t *host) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    object.stopRequested = YES;
    /* The HOST side's shutdown request — a failed event emit asks for
     * the teardown (see RunState.emit's catch in macos/root.zig). Not
     * the quit verb's landing point: that is
     * native_sdk_appkit_request_stop below. Queued while the run loop
     * is live so the emit lands on the next turn at top level. Before
     * the run loop exists (a failed START handler requests shutdown
     * synchronously — runWithCallback's didShutdown check) the inline
     * emit stays, or the request would strand. */
    if (!object.cefLoopRunning) {
        [object emitShutdown];
        [object stop];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [object emitShutdown];
        [object stop];
    });
}

void native_sdk_appkit_request_stop(native_sdk_appkit_host_t *host) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    object.stopRequested = YES;
    /* The quit VERB's landing point (fx.quitApp), same contract as the
     * AppKit host's: the verb lands mid dispatch, and a synchronous
     * SHUTDOWN emit would nest the shutdown dispatch inside the
     * requesting command's — the session recorder seals the journal on
     * the nested commit and loses the command record (replay
     * diverges). While the run loop is live the main-queue hop defers
     * the emit to the next turn. Before the CEF loop a quit from
     * App.start's update must NOT fall back to an inline emit (the
     * same nesting bug, just pre-run) — the request parks in
     * pendingPreRunStop and runWithCallback drains it at top level
     * once the pre-run dispatch that carried it returns. (The inline
     * pre-run emit lives only in native_sdk_appkit_stop above, for the
     * host-side failed-START request.) */
    if (!object.cefLoopRunning) {
        object.pendingPreRunStop = YES;
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [object emitShutdown];
        [object stop];
    });
}

void native_sdk_appkit_load_webview(native_sdk_appkit_host_t *host, const char *source, size_t source_len, int source_kind, const char *asset_root, size_t asset_root_len, const char *asset_entry, size_t asset_entry_len, const char *asset_origin, size_t asset_origin_len, int spa_fallback) {
    native_sdk_appkit_load_window_webview(host, 1, source, source_len, source_kind, asset_root, asset_root_len, asset_entry, asset_entry_len, asset_origin, asset_origin_len, spa_fallback);
}

void native_sdk_appkit_load_window_webview(native_sdk_appkit_host_t *host, uint64_t window_id, const char *source, size_t source_len, int source_kind, const char *asset_root, size_t asset_root_len, const char *asset_entry, size_t asset_entry_len, const char *asset_origin, size_t asset_origin_len, int spa_fallback) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    NSString *sourceString = source ? [[NSString alloc] initWithBytes:source length:source_len encoding:NSUTF8StringEncoding] : @"";
    NSString *assetRoot = asset_root ? [[NSString alloc] initWithBytes:asset_root length:asset_root_len encoding:NSUTF8StringEncoding] : @"";
    NSString *assetEntry = asset_entry ? [[NSString alloc] initWithBytes:asset_entry length:asset_entry_len encoding:NSUTF8StringEncoding] : @"";
    NSString *assetOrigin = asset_origin ? [[NSString alloc] initWithBytes:asset_origin length:asset_origin_len encoding:NSUTF8StringEncoding] : @"";
    [object loadSource:sourceString ?: @""
                  kind:source_kind
             assetRoot:assetRoot ?: @""
                 entry:assetEntry ?: @""
                origin:assetOrigin ?: @""
           spaFallback:(spa_fallback != 0)
              windowId:window_id];
}

void native_sdk_appkit_set_bridge_callback(native_sdk_appkit_host_t *host, native_sdk_appkit_bridge_callback_t callback, void *context) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    object.bridgeCallback = callback;
    object.bridgeContext = context;
}

void native_sdk_appkit_bridge_respond(native_sdk_appkit_host_t *host, const char *response, size_t response_len) {
    native_sdk_appkit_bridge_respond_window(host, 1, response, response_len);
}

void native_sdk_appkit_bridge_respond_window(native_sdk_appkit_host_t *host, uint64_t window_id, const char *response, size_t response_len) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    NSString *responseString = response ? [[NSString alloc] initWithBytes:response length:response_len encoding:NSUTF8StringEncoding] : @"{}";
    [object completeBridgeWithResponse:responseString ?: @"{}" windowId:window_id];
}

void native_sdk_appkit_bridge_respond_webview(native_sdk_appkit_host_t *host, uint64_t window_id, const char *webview_label, size_t webview_label_len, const char *response, size_t response_len) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    NSString *labelString = webview_label ? [[NSString alloc] initWithBytes:webview_label length:webview_label_len encoding:NSUTF8StringEncoding] : @"main";
    NSString *responseString = response ? [[NSString alloc] initWithBytes:response length:response_len encoding:NSUTF8StringEncoding] : @"{}";
    [object completeBridgeWithResponse:responseString ?: @"{}" windowId:window_id webViewLabel:labelString ?: @"main"];
}

void native_sdk_appkit_emit_window_event(native_sdk_appkit_host_t *host, uint64_t window_id, const char *name, size_t name_len, const char *detail_json, size_t detail_json_len) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    NSString *nameString = name ? [[NSString alloc] initWithBytes:name length:name_len encoding:NSUTF8StringEncoding] : @"";
    NSString *detailString = detail_json ? [[NSString alloc] initWithBytes:detail_json length:detail_json_len encoding:NSUTF8StringEncoding] : @"null";
    [object emitEventNamed:nameString ?: @"" detailJSON:detailString ?: @"null" windowId:window_id];
}

void native_sdk_appkit_set_webview_security(native_sdk_appkit_host_t *host, const native_sdk_webview_policy_t *views, size_t count) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    native_sdk_webview_policies_t policies = { views, count };
    object.webViewPolicies = policies;
}

void native_sdk_appkit_set_security_policy(native_sdk_appkit_host_t *host, const char *allowed_origins, size_t allowed_origins_len, const char *external_urls, size_t external_urls_len, int external_action) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    NSArray<NSString *> *origins = NativeSdkPolicyListFromBytes(allowed_origins, allowed_origins_len, @[ @"zero://app", @"zero://inline" ]);
    NSArray<NSString *> *externalURLs = NativeSdkPolicyListFromBytes(external_urls, external_urls_len, @[]);
    [object setAllowedNavigationOrigins:origins externalURLs:externalURLs externalAction:external_action];
}

void native_sdk_appkit_set_menus(native_sdk_appkit_host_t *host, const char *const *menu_titles, const size_t *menu_title_lens, size_t menu_count, const uint32_t *item_menu_indices, const char *const *item_labels, const size_t *item_label_lens, const char *const *item_commands, const size_t *item_command_lens, const char *const *item_keys, const size_t *item_key_lens, const uint32_t *item_modifiers, const int *item_separators, const int *item_enabled, const int *item_checked, size_t item_count) {
    (void)host;
    (void)menu_titles;
    (void)menu_title_lens;
    (void)menu_count;
    (void)item_menu_indices;
    (void)item_labels;
    (void)item_label_lens;
    (void)item_commands;
    (void)item_command_lens;
    (void)item_keys;
    (void)item_key_lens;
    (void)item_modifiers;
    (void)item_separators;
    (void)item_enabled;
    (void)item_checked;
    (void)item_count;
}

int native_sdk_appkit_create_view(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len, int kind, const char *parent, size_t parent_len, double x, double y, double width, double height, int layer, int visible, int enabled, const char *role, size_t role_len, const char *accessibility_label, size_t accessibility_label_len, const char *text, size_t text_len, const char *command, size_t command_len) {
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    (void)kind;
    (void)parent;
    (void)parent_len;
    (void)x;
    (void)y;
    (void)width;
    (void)height;
    (void)layer;
    (void)visible;
    (void)enabled;
    (void)role;
    (void)role_len;
    (void)accessibility_label;
    (void)accessibility_label_len;
    (void)text;
    (void)text_len;
    (void)command;
    (void)command_len;
    return 0;
}

int native_sdk_appkit_update_view(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len, int has_frame, double x, double y, double width, double height, int has_layer, int layer, int has_visible, int visible, int has_enabled, int enabled, int has_role, const char *role, size_t role_len, int has_accessibility_label, const char *accessibility_label, size_t accessibility_label_len, int has_text, const char *text, size_t text_len, int has_command, const char *command, size_t command_len) {
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    (void)has_frame;
    (void)x;
    (void)y;
    (void)width;
    (void)height;
    (void)has_layer;
    (void)layer;
    (void)has_visible;
    (void)visible;
    (void)has_enabled;
    (void)enabled;
    (void)has_role;
    (void)role;
    (void)role_len;
    (void)has_accessibility_label;
    (void)accessibility_label;
    (void)accessibility_label_len;
    (void)has_text;
    (void)text;
    (void)text_len;
    (void)has_command;
    (void)command;
    (void)command_len;
    return 0;
}

int native_sdk_appkit_set_view_frame(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len, double x, double y, double width, double height) {
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    (void)x;
    (void)y;
    (void)width;
    (void)height;
    return 0;
}

int native_sdk_appkit_set_view_visible(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len, int visible) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    NSString *name = [[NSString alloc] initWithBytes:label length:label_len encoding:NSUTF8StringEncoding];
    NSView *view = object.webviewViews[[object webViewKeyForWindow:window_id label:name]];
    if (!view) return 0;
    NSResponder *responder = view.window.firstResponder;
    BOOL focused = [responder isKindOfClass:NSView.class] && [(NSView *)responder isDescendantOf:view];
    view.hidden = !visible;
    if (!visible && focused && object.browsers) {
        auto main = object.browsers->find(window_id);
        if (main != object.browsers->end() && main->second) main->second->GetHost()->SetFocus(true);
    }
    return 1;
}

int native_sdk_appkit_set_view_cursor(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len, int cursor) {
    // Native child views are system-engine-only (create_view above); no
    // view exists for the label, so this reports it like the other stubs.
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    (void)cursor;
    return 0;
}

int native_sdk_appkit_focus_view(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len) {
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    return 0;
}

int native_sdk_appkit_close_view(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len) {
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    return 0;
}

void native_sdk_appkit_set_shortcuts(native_sdk_appkit_host_t *host, const char *const *ids, const size_t *id_lens, const char *const *keys, const size_t *key_lens, const uint32_t *modifiers, size_t count) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    [object setShortcutsWithIds:ids idLengths:id_lens keys:keys keyLengths:key_lens modifiers:modifiers count:count];
}

int native_sdk_appkit_create_window(native_sdk_appkit_host_t *host, uint64_t window_id, const char *window_title, size_t window_title_len, const char *window_label, size_t window_label_len, double x, double y, double width, double height, int restore_frame, int initial_placement, int restore_policy, int resizable, int titlebar_style, int show_policy, uint32_t window_flags) {
    if ((window_flags & (1u << 0)) != 0) return 0;
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    NSString *titleString = window_title ? [[NSString alloc] initWithBytes:window_title length:window_title_len encoding:NSUTF8StringEncoding] : @"native-sdk";
    NSString *labelString = window_label ? [[NSString alloc] initWithBytes:window_label length:window_label_len encoding:NSUTF8StringEncoding] : @"";
    if (![object createWindowWithId:window_id title:titleString ?: @"native-sdk" label:labelString ?: @"" x:x y:y width:width height:height restoreFrame:(restore_frame != 0) initialPlacement:initial_placement restorePolicy:restore_policy resizable:(resizable != 0) titlebarStyle:titlebar_style windowFlags:window_flags makeMain:NO]) return 0;
    // Apply chrome and overlay presentation while still hidden, then
    // reveal once so a secondary window cannot flash its default frame.
    if (show_policy == 2) {
        [object.policyHiddenWindows addObject:@(window_id)];
    } else {
        [object orderWindowForImplicitShow:window_id];
    }
    return 1;
}

int native_sdk_appkit_focus_window(native_sdk_appkit_host_t *host, uint64_t window_id) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    if (!object.windows[@(window_id)]) return 0;
    [object focusWindowWithId:window_id];
    return 1;
}

int native_sdk_appkit_set_window_color_scheme(native_sdk_appkit_host_t *host, uint64_t window_id, int color_scheme) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    NSWindow *window = object.windows[@(window_id)];
    if (!window || color_scheme < 0 || color_scheme > 2) return 0;
    NSAppearance *appearance = color_scheme == 0 ? nil : [NSAppearance appearanceNamed:
        color_scheme == 2 ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
    if (window.appearance == appearance || [window.appearance isEqual:appearance]) return 1;
    // Keep system observation independent from the app's window override.
    window.appearance = appearance;
    [window.contentView setNeedsDisplay:YES];
    return 1;
}

int native_sdk_appkit_close_window(native_sdk_appkit_host_t *host, uint64_t window_id) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    if (!object.windows[@(window_id)]) return 0;
    [object closeWindowWithId:window_id];
    return 1;
}

int native_sdk_appkit_set_window_zoomed(native_sdk_appkit_host_t *host, uint64_t window_id, int zoomed) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    return NativeSdkSetWindowZoomed(object.windows, window_id, zoomed);
}

int native_sdk_appkit_request_close_window(native_sdk_appkit_host_t *host, uint64_t window_id) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    return NativeSdkRequestWindowClose(object.windows, window_id);
}

int native_sdk_appkit_minimize_window(native_sdk_appkit_host_t *host, uint64_t window_id) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    if (!object.windows[@(window_id)]) return 0;
    [object miniaturizeWindowWithId:window_id];
    return 1;
}

int native_sdk_appkit_hide_window(native_sdk_appkit_host_t *host, uint64_t window_id) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    if (!object.windows[@(window_id)]) return 0;
    [object hideWindowWithId:window_id];
    return 1;
}

int native_sdk_appkit_show_window(native_sdk_appkit_host_t *host, uint64_t window_id) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    if (!object.windows[@(window_id)]) return 0;
    // Synchronous by the time it returns 1: the method owns the
    // on-main/off-main split (closeWindowWithId:'s shape), so the
    // runtime's post-success focus bookkeeping never runs against a
    // still-queued show.
    [object showWindowWithId:window_id];
    return 1;
}

// The Chromium host keeps no placement cache yet (`window_placement_fn`
// stays null for the .chromium engine, so the runtime keeps persisting
// the frame events' own values here) and does not open windows zoomed.
// Both entry points exist so the shared platform layer links.
int native_sdk_appkit_window_placement(native_sdk_appkit_host_t *host, uint64_t window_id, double *x, double *y, double *width, double *height, int *maximized) {
    (void)host;
    (void)window_id;
    (void)x;
    (void)y;
    (void)width;
    (void)height;
    (void)maximized;
    return 0;
}

int native_sdk_appkit_window_frame(native_sdk_appkit_host_t *host, uint64_t window_id, double *x, double *y, double *width, double *height, double *scale, int *maximized) {
    (void)host;
    (void)window_id;
    (void)x;
    (void)y;
    (void)width;
    (void)height;
    (void)scale;
    (void)maximized;
    return 0;
}

int native_sdk_appkit_set_dock_presence(native_sdk_appkit_host_t *host, int visible) {
    (void)host;
    NSApplicationActivationPolicy policy = visible ? NSApplicationActivationPolicyRegular : NSApplicationActivationPolicyAccessory;
    BOOL changed = [NSApp setActivationPolicy:policy];
    return changed || NSApp.activationPolicy == policy ? 1 : 0;
}

int native_sdk_appkit_launch_at_login_status(native_sdk_appkit_host_t *host) {
    (void)host;
    return NativeSdkLaunchAtLoginStatus();
}

int native_sdk_appkit_set_launch_at_login(native_sdk_appkit_host_t *host, int enabled) {
    (void)host;
    return NativeSdkSetLaunchAtLogin(enabled != 0);
}

int native_sdk_appkit_set_window_close_policy(native_sdk_appkit_host_t *host, uint64_t window_id, int close_policy) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    if (!object.windows[@(window_id)]) return 0;
    object.windowClosePolicies[@(window_id)] = @(close_policy);
    return 1;
}

int native_sdk_appkit_start_window_drag(native_sdk_appkit_host_t *host, uint64_t window_id) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    NSWindow *window = object.windows[@(window_id)];
    if (!window) return 0;
    NSEvent *event = NSApp.currentEvent;
    if (!event) return 1;
    if (event.type != NSEventTypeLeftMouseDown && event.type != NSEventTypeLeftMouseDragged) return 1;
    if (event.type == NSEventTypeLeftMouseDown && event.clickCount >= 2) {
        NSString *action = [[NSUserDefaults standardUserDefaults] stringForKey:@"AppleActionOnDoubleClick"] ?: @"Maximize";
        if ([action isEqualToString:@"Minimize"]) {
            [window performMiniaturize:nil];
        } else if (![action isEqualToString:@"None"]) {
            [window performZoom:nil];
        }
        return 1;
    }
    [window performWindowDragWithEvent:event];
    return 1;
}

int native_sdk_appkit_window_chrome_insets(native_sdk_appkit_host_t *host, uint64_t window_id, double *top, double *left, double *bottom, double *right, double *buttons_x, double *buttons_y, double *buttons_width, double *buttons_height) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    NSWindow *window = object.windows[@(window_id)];
    if (!window) return 0;
    *top = 0;
    *left = 0;
    *bottom = 0;
    *right = 0;
    *buttons_x = 0;
    *buttons_y = 0;
    *buttons_width = 0;
    *buttons_height = 0;
    if ((window.styleMask & NSWindowStyleMaskFullSizeContentView) == 0) return 1;
    NSView *contentView = window.contentView;
    if (!contentView) return 1;
    NSRect contentBounds = contentView.bounds;
    NSRect layoutRect = [contentView convertRect:window.contentLayoutRect fromView:nil];
    double titlebarHeight = NSMaxY(contentBounds) - NSMaxY(layoutRect);
    if (titlebarHeight <= 0.5) return 1;
    *top = titlebarHeight;
    NSButton *buttons[3] = {
        [window standardWindowButton:NSWindowCloseButton],
        [window standardWindowButton:NSWindowMiniaturizeButton],
        [window standardWindowButton:NSWindowZoomButton],
    };
    NSRect cluster = NSZeroRect;
    BOOL anyButtonVisible = NO;
    for (size_t index = 0; index < 3; index += 1) {
        NSButton *button = buttons[index];
        if (!button || button.hidden || !button.superview) continue;
        NSRect buttonFrame = [contentView convertRect:button.frame fromView:button.superview];
        cluster = anyButtonVisible ? NSUnionRect(cluster, buttonFrame) : buttonFrame;
        anyButtonVisible = YES;
    }
    if (!anyButtonVisible) return 1;
    *buttons_x = NSMinX(cluster);
    *buttons_y = NSMaxY(contentBounds) - NSMaxY(cluster);
    *buttons_width = NSWidth(cluster);
    *buttons_height = NSHeight(cluster);
    if (NSMinX(cluster) < NSMidX(contentBounds)) {
        *left = NSMaxX(cluster) + (NSMinX(cluster) - NSMinX(contentBounds));
    } else {
        *right = (NSMaxX(contentBounds) - NSMinX(cluster)) + (NSMaxX(contentBounds) - NSMaxX(cluster));
    }
    return 1;
}

int native_sdk_appkit_create_webview(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len, const char *url, size_t url_len, double x, double y, double width, double height, int layer, int transparent, int bridge_enabled) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    NSString *labelString = label ? [[NSString alloc] initWithBytes:label length:label_len encoding:NSUTF8StringEncoding] : @"";
    NSString *urlString = url ? [[NSString alloc] initWithBytes:url length:url_len encoding:NSUTF8StringEncoding] : @"";
    return [object createWebViewInWindow:window_id label:labelString ?: @"" url:urlString ?: @"" x:x y:y width:width height:height layer:layer transparent:transparent != 0 bridgeEnabled:(bridge_enabled & 1) != 0 windowDragRegions:(bridge_enabled & 2) != 0] ? 1 : 0;
}

int native_sdk_appkit_set_webview_frame(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len, double x, double y, double width, double height) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    NSString *labelString = label ? [[NSString alloc] initWithBytes:label length:label_len encoding:NSUTF8StringEncoding] : @"";
    return [object setWebViewFrameInWindow:window_id label:labelString ?: @"" x:x y:y width:width height:height] ? 1 : 0;
}

void native_sdk_appkit_reload_webview(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    NSString *name = [[NSString alloc] initWithBytes:label length:label_len encoding:NSUTF8StringEncoding];
    if (name) [object reloadWebViewInWindow:window_id label:name];
}

int native_sdk_appkit_webview_action(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len, int action) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    NSString *name = [[NSString alloc] initWithBytes:label length:label_len encoding:NSUTF8StringEncoding];
    NSString *key = [object webViewKeyForWindow:window_id label:name];
    if (!object.webviewViews[key] || !object.webviewBrowsers || !object.webviewCefClients) return 0;
    const auto entry = object.webviewBrowsers->find(key.UTF8String);
    if (entry == object.webviewBrowsers->end() || !entry->second) return 1; // still creating the browser
    auto browser = entry->second;
    switch (action) {
        case NATIVE_SDK_GO_BACK:
        case NATIVE_SDK_GO_FORWARD: {
            // Chromium's toolbar actions can skip entries created without
            // user activation in either direction. Traverse one entry.
            const bool back = action == NATIVE_SDK_GO_BACK;
            const auto history = NativeSdkCefHistory::Read(browser);
            if (back ? history->back : history->forward) {
                auto frame = browser->GetMainFrame();
                if (frame) frame->ExecuteJavaScript(back ? "history.back()" : "history.forward()", "", 0);
            }
            break;
        }
        case NATIVE_SDK_STOP:
            if (browser->IsLoading()) browser->StopLoad();
            break;
        case NATIVE_SDK_RELOAD: {
            auto client = object.webviewCefClients->find(key.UTF8String);
            if (client != object.webviewCefClients->end() && client->second->HasCommittedPage()) browser->Reload();
            else [object reloadWebViewInWindow:window_id label:name];
            break;
        }
        default: return 0;
    }
    return 1;
}

int native_sdk_appkit_navigate_webview(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len, const char *url, size_t url_len) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    NSString *labelString = label ? [[NSString alloc] initWithBytes:label length:label_len encoding:NSUTF8StringEncoding] : @"";
    NSString *urlString = url ? [[NSString alloc] initWithBytes:url length:url_len encoding:NSUTF8StringEncoding] : @"";
    return [object navigateWebViewInWindow:window_id label:labelString ?: @"" url:urlString ?: @""] ? 1 : 0;
}

int native_sdk_appkit_set_webview_zoom(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len, double zoom) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    NSString *labelString = label ? [[NSString alloc] initWithBytes:label length:label_len encoding:NSUTF8StringEncoding] : @"";
    return [object setWebViewZoomInWindow:window_id label:labelString ?: @"" zoom:zoom] ? 1 : 0;
}

int native_sdk_appkit_set_webview_layer(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len, int layer) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    NSString *labelString = label ? [[NSString alloc] initWithBytes:label length:label_len encoding:NSUTF8StringEncoding] : @"";
    return [object setWebViewLayerInWindow:window_id label:labelString ?: @"" layer:layer] ? 1 : 0;
}

int native_sdk_appkit_close_webview(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    NSString *labelString = label ? [[NSString alloc] initWithBytes:label length:label_len encoding:NSUTF8StringEncoding] : @"";
    return [object closeWebViewInWindow:window_id label:labelString ?: @""] ? 1 : 0;
}

void native_sdk_appkit_start_timer(native_sdk_appkit_host_t *host, uint64_t timer_id, uint64_t interval_ns, int repeats) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    [object startAppTimerWithId:timer_id intervalNs:interval_ns repeats:(repeats != 0)];
}

void native_sdk_appkit_cancel_timer(native_sdk_appkit_host_t *host, uint64_t timer_id) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    [object cancelAppTimerWithId:timer_id];
}

void native_sdk_appkit_wake(native_sdk_appkit_host_t *host) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    [object wakeFromAnyThread];
}

/* Audio playback lives in the system-engine AppKit host (AVAudioPlayer).
 * The Chromium host reports the feature unsupported and the Zig side
 * refuses before calling, so these exist only to satisfy the shared C
 * ABI — each answers with its honest failure code. */
int native_sdk_appkit_audio_load(native_sdk_appkit_host_t *host, const char *path, size_t path_len) {
    (void)host;
    (void)path;
    (void)path_len;
    return 2;
}

int native_sdk_appkit_audio_load_url(native_sdk_appkit_host_t *host, const char *url, size_t url_len, const char *cache_path, size_t cache_path_len, uint64_t expected_bytes) {
    (void)host;
    (void)url;
    (void)url_len;
    (void)cache_path;
    (void)cache_path_len;
    (void)expected_bytes;
    return 2;
}

int native_sdk_appkit_audio_play(native_sdk_appkit_host_t *host) {
    (void)host;
    return 0;
}

int native_sdk_appkit_audio_pause(native_sdk_appkit_host_t *host) {
    (void)host;
    return 0;
}

int native_sdk_appkit_audio_stop(native_sdk_appkit_host_t *host) {
    (void)host;
    return 0;
}

int native_sdk_appkit_audio_seek(native_sdk_appkit_host_t *host, uint64_t position_ms) {
    (void)host;
    (void)position_ms;
    return 0;
}

int native_sdk_appkit_audio_set_volume(native_sdk_appkit_host_t *host, double volume) {
    (void)host;
    (void)volume;
    return 0;
}

/* Video playback lives in the system-engine AppKit host (AVFoundation).
 * The Chromium host reports the feature unsupported and the Zig side
 * refuses before calling, so these exist only to satisfy the shared C
 * ABI — each answers with its honest failure code. */
int native_sdk_appkit_video_load(native_sdk_appkit_host_t *host, const char *path, size_t path_len, uint64_t token, native_sdk_appkit_video_sink_push_t push_fn, void *push_context) {
    (void)host;
    (void)path;
    (void)path_len;
    (void)token;
    (void)push_fn;
    (void)push_context;
    return 2;
}

int native_sdk_appkit_video_load_url(native_sdk_appkit_host_t *host, const char *url, size_t url_len, uint64_t token, native_sdk_appkit_video_sink_push_t push_fn, void *push_context) {
    (void)host;
    (void)url;
    (void)url_len;
    (void)token;
    (void)push_fn;
    (void)push_context;
    return 2;
}

int native_sdk_appkit_video_play(native_sdk_appkit_host_t *host) {
    (void)host;
    return 0;
}

int native_sdk_appkit_video_pause(native_sdk_appkit_host_t *host) {
    (void)host;
    return 0;
}

int native_sdk_appkit_video_stop(native_sdk_appkit_host_t *host) {
    (void)host;
    return 0;
}

int native_sdk_appkit_video_seek(native_sdk_appkit_host_t *host, uint64_t position_ms) {
    (void)host;
    (void)position_ms;
    return 0;
}

int native_sdk_appkit_video_set_volume(native_sdk_appkit_host_t *host, double volume) {
    (void)host;
    (void)volume;
    return 0;
}

int native_sdk_appkit_video_set_muted(native_sdk_appkit_host_t *host, int muted) {
    (void)host;
    (void)muted;
    return 0;
}

int native_sdk_appkit_video_set_loop(native_sdk_appkit_host_t *host, int loop) {
    (void)host;
    (void)loop;
    return 0;
}

void native_sdk_appkit_request_frame(native_sdk_appkit_host_t *host) {
    // The AppKit host pauses FRAME events when idle, so a cross-thread
    // frame request is how the automation arrival watcher wakes it. The
    // Chromium host pumps FRAME unconditionally at 60Hz from its
    // frame timer (see emitFrame), so the next tick is never more
    // than ~16 ms away and a request has nothing to add.
    (void)host;
}

/* GPU-surface compositing (pixel/packet presents, image store, scroll
 * drivers, widget accessibility trees) is implemented by the system-engine
 * AppKit host only; the Chromium host renders every window through the web
 * engine and creates no gpu-surface views (see native_sdk_appkit_create_view
 * above). These report failure through the same channel as an unknown view
 * so callers see an explicit error instead of silently dropped frames. */
int native_sdk_appkit_adopt_view_surface(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len, void *ns_view) {
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    (void)ns_view;
    return 0;
}

int native_sdk_appkit_release_view_surface(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len) {
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    return 0;
}

int native_sdk_appkit_request_gpu_surface_frame(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len) {
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    return 0;
}

int native_sdk_appkit_note_gpu_surface_input(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len) {
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    return 0;
}

int native_sdk_appkit_set_gpu_surface_scroll_drivers(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len, const native_sdk_appkit_scroll_driver_t *drivers, size_t count, const native_sdk_appkit_scroll_occluder_t *occluders, size_t occluder_count) {
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    (void)drivers;
    (void)count;
    (void)occluders;
    (void)occluder_count;
    return 0;
}

int native_sdk_appkit_present_gpu_surface_pixels(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len, size_t width, size_t height, double scale, int has_dirty_rect, double dirty_x, double dirty_y, double dirty_width, double dirty_height, const uint8_t *rgba8, size_t rgba8_len) {
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    (void)width;
    (void)height;
    (void)scale;
    (void)has_dirty_rect;
    (void)dirty_x;
    (void)dirty_y;
    (void)dirty_width;
    (void)dirty_height;
    (void)rgba8;
    (void)rgba8_len;
    return 0;
}

int native_sdk_appkit_present_gpu_surface_packet(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len, double surface_width, double surface_height, double scale, uint8_t clear_r, uint8_t clear_g, uint8_t clear_b, uint8_t clear_a, int requires_render, size_t command_count, size_t unsupported_command_count, int representable, const uint8_t *json, size_t json_len) {
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    (void)surface_width;
    (void)surface_height;
    (void)scale;
    (void)clear_r;
    (void)clear_g;
    (void)clear_b;
    (void)clear_a;
    (void)requires_render;
    (void)command_count;
    (void)unsupported_command_count;
    (void)representable;
    (void)json;
    (void)json_len;
    return 0;
}

int native_sdk_appkit_present_gpu_surface_packet_binary(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len, double surface_width, double surface_height, double scale, uint8_t clear_r, uint8_t clear_g, uint8_t clear_b, uint8_t clear_a, int requires_render, size_t command_count, size_t unsupported_command_count, int representable, const uint8_t *packet, size_t packet_len) {
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    (void)surface_width;
    (void)surface_height;
    (void)scale;
    (void)clear_r;
    (void)clear_g;
    (void)clear_b;
    (void)clear_a;
    (void)requires_render;
    (void)command_count;
    (void)unsupported_command_count;
    (void)representable;
    (void)packet;
    (void)packet_len;
    return 0;
}

int native_sdk_appkit_upload_gpu_surface_image(native_sdk_appkit_host_t *host, uint64_t image_id, size_t width, size_t height, const uint8_t *rgba8, size_t rgba8_len) {
    (void)host;
    (void)image_id;
    (void)width;
    (void)height;
    (void)rgba8;
    (void)rgba8_len;
    return 0;
}

int native_sdk_appkit_remove_gpu_surface_image(native_sdk_appkit_host_t *host, uint64_t image_id) {
    (void)host;
    (void)image_id;
    return 0;
}

int native_sdk_appkit_update_widget_accessibility(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len, const native_sdk_appkit_widget_accessibility_node_t *nodes, size_t node_count) {
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    (void)nodes;
    (void)node_count;
    return 0;
}

/* The Chromium host has no packet text renderer and reports no host text
 * metrics (see native_sdk_appkit_measure_text below), so a registered
 * face has no host-side consumer: the engine's font-aware provider
 * measures registered ids and the reference path inks them. Accept the
 * registration so `Options.fonts` apps start identically under both
 * hosts; refusing here would fail startup for a face this host never
 * resolves. */
int native_sdk_appkit_register_font(uint64_t font_id, const uint8_t *bytes, size_t bytes_len, uint64_t *out_token) {
    /* Token 0 is the honest report for a stateless accept: nothing was
     * installed, so there is no registration a token could own and
     * nothing a later unregister could remove. */
    if (out_token) *out_token = 0;
    if (font_id == 0 || !bytes || bytes_len == 0 || !out_token) return 0;
    return 1;
}

/* Teardown twin of the stateless accept above: registration retained no
 * host state here, so Runtime.deinit's per-id unregister has nothing to
 * return — accept it (whatever token rides it) for the same
 * start-identically reason. */
int native_sdk_appkit_unregister_font(uint64_t font_id, uint64_t token) {
    (void)token;
    if (font_id == 0) return 0;
    return 1;
}

/* The Chromium host has no packet text renderer, so there are no host
 * metrics to match: return the documented negative sentinel and the canvas
 * provider uses its estimator (the same fallback the AppKit host takes for
 * invalid UTF-8). */
double native_sdk_appkit_measure_text(uint64_t font_id, double size, const char *text, size_t text_len) {
    (void)font_id;
    (void)size;
    (void)text;
    (void)text_len;
    return -1;
}

/* Batched advances twin of the decline above: no host metrics means no
 * host advances either. Returning 0 declines the batch, and the engine
 * takes the same estimator fallback the per-prefix seam takes — the
 * decline route is pinned by the text batch parity tests. */
int native_sdk_appkit_measure_text_advances(uint64_t font_id, double size, const char *text, size_t text_len, float *advances) {
    (void)font_id;
    (void)size;
    (void)text;
    (void)text_len;
    (void)advances;
    return 0;
}

/* Ink-bounds twin of the declines above: without host metrics there are
 * no host ink bounds either, and 0 tells the engine to keep its own. */
int native_sdk_appkit_measure_text_ink(uint64_t font_id, double size, const char *text, size_t text_len, double *min_x, double *max_x, double *min_y, double *max_y) {
    (void)font_id;
    (void)size;
    (void)text;
    (void)text_len;
    (void)min_x;
    (void)max_x;
    (void)min_y;
    (void)max_y;
    return 0;
}

/* Headless session replay activates the bundled faces a live host uses.
 * This host draws no text and declines every measurement above, so its
 * live run activates none and replay has nothing to activate either. */
void native_sdk_appkit_register_bundled_fonts(void) {}

/* Mirror of the AppKit host's decoder: ImageIO raster codecs plus NSImage's
 * system SVG rasterizer, with no host state, so both engines decode
 * identically, including concurrent calls from load workers. See appkit_host.h for the pixel-format and return-value
 * contract. */
int native_sdk_appkit_decode_image(const uint8_t *bytes, size_t bytes_len, uint8_t *pixels, size_t pixels_len, size_t max_pixels, size_t *out_width, size_t *out_height) {
    if (out_width) *out_width = 0;
    if (out_height) *out_height = 0;
    if (!bytes || bytes_len == 0 || !pixels || max_pixels == 0) return 0;
    @autoreleasepool {
        NSData *data = [NSData dataWithBytesNoCopy:(void *)bytes length:bytes_len freeWhenDone:NO];
        CGImageRef image = NULL;
        CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
        if (source) {
            CFDictionaryRef properties = CGImageSourceCopyPropertiesAtIndex(source, 0, NULL);
            int64_t source_width_value = 0;
            int64_t source_height_value = 0;
            if (properties) {
                CFNumberRef width_value = (CFNumberRef)CFDictionaryGetValue(properties, kCGImagePropertyPixelWidth);
                CFNumberRef height_value = (CFNumberRef)CFDictionaryGetValue(properties, kCGImagePropertyPixelHeight);
                if (width_value) CFNumberGetValue(width_value, kCFNumberSInt64Type, &source_width_value);
                if (height_value) CFNumberGetValue(height_value, kCFNumberSInt64Type, &source_height_value);
                CFRelease(properties);
            }
            size_t source_width = source_width_value > 0 ? (size_t)source_width_value : 0;
            size_t source_height = source_height_value > 0 ? (size_t)source_height_value : 0;
            if (source_width > 0 && source_height > 0) {
                const size_t max_dimension = native_sdk_apple_image_thumbnail_max_dimension(source_width, source_height, max_pixels);
                NSDictionary *thumbnail_options = @{
                    (NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                    (NSString *)kCGImageSourceThumbnailMaxPixelSize: @(max_dimension),
                    (NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
                };
                image = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)thumbnail_options);
            }
            CFRelease(source);
        }
        if (!image) {
            NSImage *system_image = [[NSImage alloc] initWithData:data];
            NSSize size = system_image ? system_image.size : NSZeroSize;
            if (size.width > 0 && size.height > 0 && isfinite(size.width) && isfinite(size.height)) {
                // Bound SVG rasterization before NSImage materializes the
                // screen-scale representation; see the AppKit mirror.
                const CGFloat max_raster_points = sqrt((CGFloat)max_pixels) / 2.0;
                const CGFloat raster_scale = MIN(1.0, MIN(max_raster_points / size.width, max_raster_points / size.height));
                NSRect proposed = NSMakeRect(0, 0, size.width * raster_scale, size.height * raster_scale);
                CGImageRef rendered = [system_image CGImageForProposedRect:&proposed context:nil hints:nil];
                if (rendered) image = CGImageRetain(rendered);
            }
        }
        if (!image) return 0;

        size_t width = CGImageGetWidth(image);
        size_t height = CGImageGetHeight(image);
        if (width == 0 || height == 0 || width > NATIVE_SDK_MAX_DECODED_IMAGE_DIMENSION || height > NATIVE_SDK_MAX_DECODED_IMAGE_DIMENSION) {
            CGImageRelease(image);
            return 0;
        }
        if (out_width) *out_width = width;
        if (out_height) *out_height = height;
        size_t byte_len = width * height * 4;
        if (width > max_pixels / height || byte_len / 4 / height != width || pixels_len < byte_len) {
            CGImageRelease(image);
            return -1;
        }

        CGColorSpaceRef color_space = CGColorSpaceCreateDeviceRGB();
        if (!color_space) {
            CGImageRelease(image);
            return 0;
        }
        CGContextRef context = CGBitmapContextCreate(pixels, width, height, 8, width * 4, color_space, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(color_space);
        if (!context) {
            CGImageRelease(image);
            return 0;
        }
        memset(pixels, 0, byte_len);
        CGContextSetBlendMode(context, kCGBlendModeCopy);
        CGContextDrawImage(context, CGRectMake(0, 0, (CGFloat)width, (CGFloat)height), image);
        CGContextRelease(context);
        CGImageRelease(image);

        // Un-premultiply: round to nearest so opaque pixels survive exactly.
        for (size_t offset = 0; offset < byte_len; offset += 4) {
            uint8_t alpha = pixels[offset + 3];
            if (alpha == 0) {
                pixels[offset + 0] = 0;
                pixels[offset + 1] = 0;
                pixels[offset + 2] = 0;
            } else if (alpha != 255) {
                pixels[offset + 0] = (uint8_t)MIN(255, ((size_t)pixels[offset + 0] * 255 + alpha / 2) / alpha);
                pixels[offset + 1] = (uint8_t)MIN(255, ((size_t)pixels[offset + 1] * 255 + alpha / 2) / alpha);
                pixels[offset + 2] = (uint8_t)MIN(255, ((size_t)pixels[offset + 2] * 255 + alpha / 2) / alpha);
            }
        }
        return 1;
    }
}

size_t native_sdk_appkit_clipboard_read_data(native_sdk_appkit_host_t *host, const char *mime_type, size_t mime_type_len, char *buffer, size_t buffer_len) {
    (void)host;
    NSString *type = NativeSdkPasteboardTypeForMime(mime_type, mime_type_len);
    if (!type || !buffer) return 0;
    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    NSData *data = nil;
    if ([type isEqualToString:NSPasteboardTypeString] || [type isEqualToString:NSPasteboardTypeHTML]) {
        NSString *value = [pasteboard stringForType:type] ?: @"";
        data = [value dataUsingEncoding:NSUTF8StringEncoding];
    } else {
        data = [pasteboard dataForType:type] ?: [NSData data];
    }
    if (data.length > buffer_len) return data.length;
    size_t count = data.length;
    memcpy(buffer, data.bytes, count);
    return count;
}

// 1 when written, 0 for a type this host does not take, -1 when the
// pasteboard refused the write. Reads have no failure to report: the
// pasteboard answers nil both for an absent type and a failed read.
int native_sdk_appkit_clipboard_write_data(native_sdk_appkit_host_t *host, const char *mime_type, size_t mime_type_len, const char *bytes, size_t bytes_len) {
    (void)host;
    NSString *type = NativeSdkPasteboardTypeForMime(mime_type, mime_type_len);
    if (!type || (!bytes && bytes_len > 0)) return 0;
    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    [pasteboard clearContents];
    if ([type isEqualToString:NSPasteboardTypeString] || [type isEqualToString:NSPasteboardTypeHTML]) {
        NSString *value = [[NSString alloc] initWithBytes:bytes length:bytes_len encoding:NSUTF8StringEncoding] ?: @"";
        return [pasteboard setString:value forType:type] ? 1 : -1;
    }
    NSData *data = [NSData dataWithBytes:bytes length:bytes_len];
    return [pasteboard setData:data forType:type] ? 1 : -1;
}

int native_sdk_appkit_notifications_available(void) {
    return [NativeSdkUserNotifications available] ? 1 : 0;
}

int native_sdk_appkit_show_notification(native_sdk_appkit_host_t *host, const char *title, size_t title_len, const char *subtitle, size_t subtitle_len, const char *body, size_t body_len, const char *notification_id, size_t notification_id_len, const char *action_label, size_t action_label_len, const char *token, size_t token_len) {
    if (!host) return 0;
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    NSString *titleString = title ? [[NSString alloc] initWithBytes:title length:title_len encoding:NSUTF8StringEncoding] : @"";
    NSString *subtitleString = subtitle ? [[NSString alloc] initWithBytes:subtitle length:subtitle_len encoding:NSUTF8StringEncoding] : @"";
    NSString *bodyString = body ? [[NSString alloc] initWithBytes:body length:body_len encoding:NSUTF8StringEncoding] : @"";
    NSString *identifier = notification_id ? [[NSString alloc] initWithBytes:notification_id length:notification_id_len encoding:NSUTF8StringEncoding] : @"";
    NSString *actionLabel = action_label ? [[NSString alloc] initWithBytes:action_label length:action_label_len encoding:NSUTF8StringEncoding] : @"";
    NSString *tokenString = token ? [[NSString alloc] initWithBytes:token length:token_len encoding:NSUTF8StringEncoding] : @"";
    return [[object ensureUserNotifications] showTitle:titleString subtitle:subtitleString body:bodyString identifier:identifier actionLabel:actionLabel token:tokenString] ? 1 : 0;
}

int native_sdk_appkit_open_external_url(native_sdk_appkit_host_t *host, const char *url, size_t url_len) {
    (void)host;
    NSString *urlString = url ? [[NSString alloc] initWithBytes:url length:url_len encoding:NSUTF8StringEncoding] : @"";
    if (urlString.length == 0) return 0;
    NSURL *target = [NSURL URLWithString:urlString];
    if (!target || target.scheme.length == 0) return 0;
    return [[NSWorkspace sharedWorkspace] openURL:target] ? 1 : 0;
}

int native_sdk_appkit_reveal_path(native_sdk_appkit_host_t *host, const char *path, size_t path_len) {
    (void)host;
    NSString *pathString = path ? [[NSString alloc] initWithBytes:path length:path_len encoding:NSUTF8StringEncoding] : @"";
    if (pathString.length == 0) return 0;
    NSURL *fileURL = [NSURL fileURLWithPath:pathString];
    if (!fileURL) return 0;
    [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[ fileURL ]];
    return 1;
}

/* The loaded libcef's own versions (cef_version_info), not the headers'
 * this host was compiled against. The host loads libcef before it can be
 * created, so the library is there whenever the runtime asks. */
int native_sdk_appkit_web_engine_version(native_sdk_appkit_host_t *host, char *buffer, size_t buffer_len, size_t *out_len) {
    (void)host;
    if (!buffer || !out_len) return 0;
    *out_len = 0;
    if (!g_cef_library_loaded) return 1;
    const int chrome[4] = { cef_version_info(4), cef_version_info(5), cef_version_info(6), cef_version_info(7) };
    const int cef[3] = { cef_version_info(0), cef_version_info(1), cef_version_info(2) };
    *out_len = native_sdk_format_chromium_version(chrome, cef, buffer, buffer_len);
    return 1;
}

int native_sdk_appkit_add_recent_document(native_sdk_appkit_host_t *host, const char *path, size_t path_len) {
    (void)host;
    NSString *pathString = path ? [[NSString alloc] initWithBytes:path length:path_len encoding:NSUTF8StringEncoding] : @"";
    if (pathString.length == 0) return 0;
    NSURL *fileURL = [NSURL fileURLWithPath:pathString];
    if (!fileURL) return 0;
    [[NSDocumentController sharedDocumentController] noteNewRecentDocumentURL:fileURL];
    return 1;
}

int native_sdk_appkit_clear_recent_documents(native_sdk_appkit_host_t *host) {
    (void)host;
    [[NSDocumentController sharedDocumentController] clearRecentDocuments:nil];
    return 1;
}

int native_sdk_appkit_set_credential(native_sdk_appkit_host_t *host, const char *service, size_t service_len, const char *account, size_t account_len, const char *secret, size_t secret_len, native_sdk_credential_status_t *out_status) {
    (void)host;
    @autoreleasepool {
        NSString *serviceString = NativeSdkStringFromBytes(service, service_len);
        NSString *accountString = NativeSdkStringFromBytes(account, account_len);
        if (serviceString.length == 0 || accountString.length == 0 || (!secret && secret_len > 0)) return 0;
        NSData *secretData = [NSData dataWithBytes:secret length:secret_len];
        NSMutableDictionary *query = NativeSdkCredentialQuery(serviceString, accountString);
        NSDictionary *update = @{ (__bridge id)kSecValueData: secretData };
        OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)update);
        if (status == errSecItemNotFound) {
            query[(__bridge id)kSecValueData] = secretData;
            status = SecItemAdd((__bridge CFDictionaryRef)query, NULL);
        }
        out_status->code = status;
        return NativeSdkCredentialStatus(status, -1);
    }
}

size_t native_sdk_appkit_get_credential(native_sdk_appkit_host_t *host, const char *service, size_t service_len, const char *account, size_t account_len, char *buffer, size_t buffer_len, native_sdk_credential_status_t *out_status) {
    (void)host;
    @autoreleasepool {
        NSString *serviceString = NativeSdkStringFromBytes(service, service_len);
        NSString *accountString = NativeSdkStringFromBytes(account, account_len);
        if (serviceString.length == 0 || accountString.length == 0 || (!buffer && buffer_len > 0)) return SIZE_MAX - 1;
        NSMutableDictionary *query = NativeSdkCredentialQuery(serviceString, accountString);
        query[(__bridge id)kSecReturnData] = @YES;
        query[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
        CFTypeRef result = NULL;
        OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
        out_status->code = status;
        if (status == errSecItemNotFound) return SIZE_MAX;
        if (status == errSecInteractionNotAllowed || status == errSecNotAvailable) return SIZE_MAX - 2;
        if (status == errSecAuthFailed || status == errSecUserCanceled || status == errSecMissingEntitlement) return SIZE_MAX - 3;
        if (status != errSecSuccess || !result) return SIZE_MAX - 1;
        NSData *data = CFBridgingRelease(result);
        if (data.length > buffer_len) return data.length;
        memcpy(buffer, data.bytes, data.length);
        return data.length;
    }
}

int native_sdk_appkit_delete_credential(native_sdk_appkit_host_t *host, const char *service, size_t service_len, const char *account, size_t account_len, native_sdk_credential_status_t *out_status) {
    (void)host;
    @autoreleasepool {
        NSString *serviceString = NativeSdkStringFromBytes(service, service_len);
        NSString *accountString = NativeSdkStringFromBytes(account, account_len);
        if (serviceString.length == 0 || accountString.length == 0) return 0;
        NSMutableDictionary *query = NativeSdkCredentialQuery(serviceString, accountString);
        OSStatus status = SecItemDelete((__bridge CFDictionaryRef)query);
        out_status->code = status;
        return NativeSdkCredentialStatus(status, 0);
    }
}

/* Mirror of the AppKit host's formatter: Foundation only, no host state,
 * so both engines format Cmd.formatLocalTime identically. */
size_t native_sdk_appkit_format_local_time(native_sdk_appkit_host_t *host, int64_t timestamp_ms, int style, char *buffer, size_t buffer_len) {
    (void)host;
    if (!buffer || buffer_len == 0 || style < 0 || style > 2) return 0;
    @autoreleasepool {
        NSDate *date = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)timestamp_ms / 1000.0];
        if (!date) return 0;
        NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
        formatter.locale = [NSLocale autoupdatingCurrentLocale];
        formatter.timeZone = [NSTimeZone localTimeZone];
        formatter.dateStyle = (style == 0 || style == 2) ? NSDateFormatterShortStyle : NSDateFormatterNoStyle;
        formatter.timeStyle = (style == 1 || style == 2) ? NSDateFormatterMediumStyle : NSDateFormatterNoStyle;
        NSString *text = [formatter stringFromDate:date];
        NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding];
        if (!utf8 || utf8.length == 0 || utf8.length > buffer_len) return 0;
        memcpy(buffer, utf8.bytes, utf8.length);
        return utf8.length;
    }
}

static NSArray<NSString *> *NativeSdkParseExtensions(const char *extensions, size_t len) {
    if (!extensions || len == 0) return nil;
    NSString *str = [[NSString alloc] initWithBytes:extensions length:len encoding:NSUTF8StringEncoding];
    if (!str || str.length == 0) return nil;
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    for (NSString *ext in [str componentsSeparatedByString:@";"]) {
        NSString *trimmed = [ext stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (trimmed.length > 0) [result addObject:trimmed];
    }
    return result.count > 0 ? result : nil;
}

static size_t NativeSdkOverflowSize(size_t buffer_len) {
    return buffer_len == SIZE_MAX ? SIZE_MAX : buffer_len + 1;
}

static void NativeSdkConfigurePanelExtensions(NSSavePanel *panel, NSArray<NSString *> *extensions) {
    if (!extensions || extensions.count == 0) return;
    if (@available(macOS 11.0, *)) {
        NSMutableArray *types = [NSMutableArray array];
        for (NSString *ext in extensions) {
            UTType *type = [UTType typeWithFilenameExtension:ext];
            if (type) [types addObject:type];
        }
        if (types.count > 0) panel.allowedContentTypes = types;
    }
}

native_sdk_appkit_open_dialog_result_t native_sdk_appkit_show_open_dialog(native_sdk_appkit_host_t *host, const native_sdk_appkit_open_dialog_opts_t *opts, char *buffer, size_t buffer_len) {
    (void)host;
    native_sdk_appkit_open_dialog_result_t result = { .count = 0, .bytes_written = 0 };
    @autoreleasepool {
        NSOpenPanel *panel = [NSOpenPanel openPanel];
        if (opts->title && opts->title_len > 0) {
            panel.title = [[NSString alloc] initWithBytes:opts->title length:opts->title_len encoding:NSUTF8StringEncoding];
        }
        if (opts->default_path && opts->default_path_len > 0) {
            NSString *path = [[NSString alloc] initWithBytes:opts->default_path length:opts->default_path_len encoding:NSUTF8StringEncoding];
            panel.directoryURL = [NSURL fileURLWithPath:path];
        }
        panel.canChooseFiles = opts->allow_directories == 0;
        panel.canChooseDirectories = opts->allow_directories != 0;
        panel.allowsMultipleSelection = opts->allow_multiple != 0;
        NativeSdkConfigurePanelExtensions(panel, NativeSdkParseExtensions(opts->extensions, opts->extensions_len));

        if ([panel runModal] != NSModalResponseOK) return result;

        size_t offset = 0;
        BOOL overflow = NO;
        for (NSURL *url in panel.URLs) {
            NSString *path = url.path;
            NSData *data = [path dataUsingEncoding:NSUTF8StringEncoding];
            if (!data) continue;
            size_t needed = data.length + (result.count > 0 ? 1 : 0);
            if (needed > buffer_len - offset) {
                overflow = YES;
                break;
            }
            if (result.count > 0) { buffer[offset] = '\n'; offset++; }
            memcpy(buffer + offset, data.bytes, data.length);
            offset += data.length;
            result.count++;
        }
        result.bytes_written = overflow ? NativeSdkOverflowSize(buffer_len) : offset;
    }
    return result;
}

size_t native_sdk_appkit_show_save_dialog(native_sdk_appkit_host_t *host, const native_sdk_appkit_save_dialog_opts_t *opts, char *buffer, size_t buffer_len) {
    (void)host;
    @autoreleasepool {
        NSSavePanel *panel = [NSSavePanel savePanel];
        if (opts->title && opts->title_len > 0) {
            panel.title = [[NSString alloc] initWithBytes:opts->title length:opts->title_len encoding:NSUTF8StringEncoding];
        }
        if (opts->default_path && opts->default_path_len > 0) {
            NSString *path = [[NSString alloc] initWithBytes:opts->default_path length:opts->default_path_len encoding:NSUTF8StringEncoding];
            panel.directoryURL = [NSURL fileURLWithPath:path];
        }
        if (opts->default_name && opts->default_name_len > 0) {
            panel.nameFieldStringValue = [[NSString alloc] initWithBytes:opts->default_name length:opts->default_name_len encoding:NSUTF8StringEncoding];
        }
        NativeSdkConfigurePanelExtensions(panel, NativeSdkParseExtensions(opts->extensions, opts->extensions_len));

        if ([panel runModal] != NSModalResponseOK) return 0;

        NSString *path = panel.URL.path;
        NSData *data = [path dataUsingEncoding:NSUTF8StringEncoding];
        if (!data) return 0;
        size_t count = data.length;
        if (count > buffer_len) return NativeSdkOverflowSize(buffer_len);
        memcpy(buffer, data.bytes, count);
        return count;
    }
}

int native_sdk_appkit_show_message_dialog(native_sdk_appkit_host_t *host, const native_sdk_appkit_message_dialog_opts_t *opts) {
    (void)host;
    @autoreleasepool {
        NSAlert *alert = [[NSAlert alloc] init];
        switch (opts->style) {
            case 1: alert.alertStyle = NSAlertStyleWarning; break;
            case 2: alert.alertStyle = NSAlertStyleCritical; break;
            default: alert.alertStyle = NSAlertStyleInformational; break;
        }
        if (opts->title && opts->title_len > 0) {
            alert.messageText = [[NSString alloc] initWithBytes:opts->title length:opts->title_len encoding:NSUTF8StringEncoding];
        }
        if (opts->message && opts->message_len > 0) {
            alert.informativeText = [[NSString alloc] initWithBytes:opts->message length:opts->message_len encoding:NSUTF8StringEncoding];
        }
        if (opts->informative_text && opts->informative_text_len > 0) {
            alert.informativeText = [[NSString alloc] initWithBytes:opts->informative_text length:opts->informative_text_len encoding:NSUTF8StringEncoding];
        }
        native_sdk_dialog_buttons_t buttons = NativeSdkAddAlertButtons(alert, opts);
        return NativeSdkRunModalAlert(alert, buttons);
    }
}

/* Asynchronous dialogs are not offered here: root.zig leaves them unbound
 * for the Chromium engine, so the runtime shows the blocking ones above. */
int native_sdk_appkit_request_dialog(native_sdk_appkit_host_t *host, const native_sdk_appkit_dialog_request_t *request) {
    (void)host;
    (void)request;
    return 0;
}

void native_sdk_appkit_cancel_dialog(native_sdk_appkit_host_t *host, uint64_t id) {
    (void)host;
    (void)id;
}

int native_sdk_appkit_poll_dialog_result(native_sdk_appkit_host_t *host, char *buffer, size_t buffer_len, native_sdk_appkit_dialog_result_t *result) {
    (void)host;
    (void)buffer;
    (void)buffer_len;
    (void)result;
    return 0;
}

static NSImage *NativeSdkCefTrayImageWithOpacity(NSImage *source, double opacity) {
    if (!source) return nil;
    const CGFloat fraction = MAX(0.0, MIN(1.0, opacity));
    if (fraction >= 1.0) return source;
    NSImage *image = [[NSImage alloc] initWithSize:source.size];
    [image lockFocus];
    [source drawInRect:NSMakeRect(0, 0, source.size.width, source.size.height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:fraction];
    [image unlockFocus];
    // `template` is a C++ keyword, so ObjC++ cannot use the dot syntax.
    [image setTemplate:YES];
    return image;
}

static NSFontWeight NativeSdkCefTrayFontWeight(int weight) {
    switch (weight) {
        case 1: return NSFontWeightMedium;
        case 2: return NSFontWeightSemibold;
        case 3: return NSFontWeightBold;
        default: return NSFontWeightRegular;
    }
}

static void NativeSdkCefApplyTrayPresentation(NativeSdkChromiumHost *object, NativeSdkChromiumStatusItemEntry *entry, NSString *requestedTitle, double width, int tone, double iconOpacity, BOOL monospaced, double fontSize, int fontWeight) {
    if (!entry.item) return;
    entry.presentationTitle = requestedTitle ?: @"";
    entry.presentationWidth = width;
    entry.presentationTone = tone;
    entry.presentationIconOpacity = iconOpacity;
    entry.presentationMonospaced = monospaced;
    entry.presentationFontSize = fontSize;
    entry.presentationFontWeight = fontWeight;
    NSString *title = requestedTitle ?: @"";
    if (!entry.baseImage && title.length == 0) title = object.appName.length > 0 ? [object.appName substringToIndex:MIN(1, object.appName.length)] : @"Z";
    CGFloat resolvedSize = fontSize > 0 ? fontSize : 11;
    NSFontWeight resolvedWeight = NativeSdkCefTrayFontWeight(fontWeight);
    NSFont *font = monospaced ? [NSFont monospacedSystemFontOfSize:resolvedSize weight:resolvedWeight] : [NSFont systemFontOfSize:resolvedSize weight:resolvedWeight];
    if (tone == 0) {
        entry.item.button.title = title;
        entry.item.button.font = font;
        entry.item.button.contentTintColor = nil;
    } else {
        NSColor *color = tone == 1 ? NSColor.systemOrangeColor : NSColor.systemRedColor;
        entry.item.button.attributedTitle = [[NSAttributedString alloc] initWithString:title attributes:@{ NSForegroundColorAttributeName: color, NSFontAttributeName: font }];
        entry.item.button.contentTintColor = color;
    }
    entry.item.button.image = NativeSdkCefTrayImageWithOpacity(entry.baseImage, iconOpacity);
    entry.item.length = width > 0 ? width : (requestedTitle.length > 0 ? NSVariableStatusItemLength : NSSquareStatusItemLength);
}

static void NativeSdkCefApplyTrayShell(NativeSdkChromiumHost *object, NativeSdkChromiumStatusItemEntry *entry, const char *icon_path, size_t icon_path_len, const char *tooltip, size_t tooltip_len, int visible, const char *activation_command, size_t activation_command_len, const char *alternate_activation_command, size_t alternate_activation_command_len, const char *open_command, size_t open_command_len) {
    entry.baseImage = nil;
    if (icon_path && icon_path_len > 0) {
        NSString *path = [[NSString alloc] initWithBytes:icon_path length:icon_path_len encoding:NSUTF8StringEncoding];
        NSImage *image = [[NSImage alloc] initWithContentsOfFile:path];
        if (image) {
            [image setTemplate:YES];
            image.size = NSMakeSize(18, 18);
            entry.baseImage = image;
        }
    }
    entry.item.button.toolTip = tooltip && tooltip_len > 0 ? ([[NSString alloc] initWithBytes:tooltip length:tooltip_len encoding:NSUTF8StringEncoding] ?: @"") : @"";
    entry.activationCommand = activation_command ? ([[NSString alloc] initWithBytes:activation_command length:activation_command_len encoding:NSUTF8StringEncoding] ?: @"") : @"";
    entry.alternateActivationCommand = alternate_activation_command ? ([[NSString alloc] initWithBytes:alternate_activation_command length:alternate_activation_command_len encoding:NSUTF8StringEncoding] ?: @"") : @"";
    entry.openCommand = open_command ? ([[NSString alloc] initWithBytes:open_command length:open_command_len encoding:NSUTF8StringEncoding] ?: @"") : @"";
    NSStatusBarButton *button = entry.item.button;
    button.tag = (NSInteger)entry.identifier;
    button.target = object;
    button.action = (entry.activationCommand.length > 0 || entry.alternateActivationCommand.length > 0) ? @selector(statusItemActivated:) : NULL;
    if (button.action) [button sendActionOn:NSEventMaskLeftMouseUp];
    entry.item.visible = visible != 0;
}

void native_sdk_appkit_create_tray(native_sdk_appkit_host_t *host, uint32_t status_item_id, const char *icon_path, size_t icon_path_len, const char *title, size_t title_len, const char *tooltip, size_t tooltip_len, int visible, double width, int tone, double icon_opacity, int monospaced, double font_size, int font_weight, const char *activation_command, size_t activation_command_len, const char *alternate_activation_command, size_t alternate_activation_command_len, const char *open_command, size_t open_command_len) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    @autoreleasepool {
        NSNumber *key = @(status_item_id);
        NativeSdkChromiumStatusItemEntry *entry = object.statusItems[key];
        if (entry) {
            [[NSStatusBar systemStatusBar] removeStatusItem:entry.item];
        } else {
            entry = [[NativeSdkChromiumStatusItemEntry alloc] init];
            entry.identifier = status_item_id;
            object.statusItems[key] = entry;
        }
        entry.menu = nil;
        // A titled menu-bar extra needs variable width; icon-only status
        // items keep the classic square well.
        BOOL hasTitle = title != NULL && title_len > 0;
        entry.item = [[NSStatusBar systemStatusBar] statusItemWithLength:hasTitle ? NSVariableStatusItemLength : NSSquareStatusItemLength];
        NSString *titleString = hasTitle ? ([[NSString alloc] initWithBytes:title length:title_len encoding:NSUTF8StringEncoding] ?: @"") : @"";
        NativeSdkCefApplyTrayShell(object, entry, icon_path, icon_path_len, tooltip, tooltip_len, visible, activation_command, activation_command_len, alternate_activation_command, alternate_activation_command_len, open_command, open_command_len);
        NativeSdkCefApplyTrayPresentation(object, entry, titleString, width, tone, icon_opacity, monospaced != 0, font_size, font_weight);
    }
}

void native_sdk_appkit_update_tray_shell(native_sdk_appkit_host_t *host, uint32_t status_item_id, const char *icon_path, size_t icon_path_len, const char *tooltip, size_t tooltip_len, int visible, const char *activation_command, size_t activation_command_len, const char *alternate_activation_command, size_t alternate_activation_command_len, const char *open_command, size_t open_command_len) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    @autoreleasepool {
        NativeSdkChromiumStatusItemEntry *entry = [object statusEntryForId:status_item_id];
        if (!entry) return;
        NativeSdkCefApplyTrayShell(object, entry, icon_path, icon_path_len, tooltip, tooltip_len, visible, activation_command, activation_command_len, alternate_activation_command, alternate_activation_command_len, open_command, open_command_len);
        NativeSdkCefApplyTrayPresentation(object, entry, entry.presentationTitle, entry.presentationWidth, entry.presentationTone, entry.presentationIconOpacity, entry.presentationMonospaced, entry.presentationFontSize, entry.presentationFontWeight);
        if (entry.activationCommand.length == 0 && entry.alternateActivationCommand.length == 0) entry.item.menu = entry.menu;
        else entry.item.menu = nil;
    }
}

static NSEventModifierFlags NativeSdkCefTrayModifiers(uint32_t modifiers) {
    NSEventModifierFlags flags = 0;
    if ((modifiers & (1u << 0)) != 0 || (modifiers & (1u << 1)) != 0) flags |= NSEventModifierFlagCommand;
    if ((modifiers & (1u << 2)) != 0) flags |= NSEventModifierFlagControl;
    if ((modifiers & (1u << 3)) != 0) flags |= NSEventModifierFlagOption;
    if ((modifiers & (1u << 4)) != 0) flags |= NSEventModifierFlagShift;
    return flags;
}

@interface NativeSdkCefTrayBarChartView : NSView
@property(nonatomic, copy) NSArray<NSNumber *> *values;
@property(nonatomic, assign) double minValue;
@property(nonatomic, assign) double maxValue;
@end

@implementation NativeSdkCefTrayBarChartView
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)dirtyRect {
    [super drawRect:dirtyRect];
    if (self.values.count == 0 || !(self.maxValue > self.minValue)) return;
    CGFloat gap = 2;
    CGFloat barWidth = MAX(1, (NSWidth(self.bounds) - gap * (self.values.count - 1)) / self.values.count);
    CGFloat x = 0;
    [NSColor.controlAccentColor setFill];
    for (NSNumber *number in self.values) {
        double fraction = (number.doubleValue - self.minValue) / (self.maxValue - self.minValue);
        fraction = MIN(MAX(fraction, 0), 1);
        CGFloat height = MAX(fraction > 0 ? 1 : 0, floor(fraction * NSHeight(self.bounds)));
        NSRectFill(NSMakeRect(x, NSHeight(self.bounds) - height, barWidth, height));
        x += barWidth + gap;
    }
}
@end

static NSString *NativeSdkCefTrayString(const char *bytes, size_t len) {
    return bytes && len > 0 ? ([[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding] ?: @"") : @"";
}

static NSView *NativeSdkCefTraySegmentedView(NativeSdkChromiumHost *object, uint32_t statusItemId, const native_sdk_appkit_tray_segment_option_t *options, size_t count) {
    NSView *row = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 320, 38)];
    NativeSdkCefTraySegmentedControl *control = [[NativeSdkCefTraySegmentedControl alloc] initWithFrame:NSMakeRect(14, 5, 292, 28)];
    control.segmentCount = count;
    control.trackingMode = NSSegmentSwitchTrackingSelectOne;
    control.target = object;
    control.action = @selector(traySegmentChanged:);
    control.tag = (NSInteger)statusItemId;
    control.sourceSelectedSegment = -1;
    control.autoresizingMask = NSViewWidthSizable;
    for (size_t i = 0; i < count; i++) {
        [control setLabel:NativeSdkCefTrayString(options[i].label, options[i].label_len) forSegment:i];
        [control setEnabled:options[i].enabled != 0 forSegment:i];
        [control setTag:(NSInteger)options[i].item_id forSegment:i];
        [control setSelected:options[i].selected != 0 forSegment:i];
        if (options[i].selected != 0) control.sourceSelectedSegment = (NSInteger)i;
    }
    [row addSubview:control];
    return row;
}

static NSView *NativeSdkCefTrayMetricView(const native_sdk_appkit_tray_metric_row_t *metric) {
    NSView *row = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 320, 58)];
    NSTextField *primary = [NSTextField labelWithString:NativeSdkCefTrayString(metric->primary_text, metric->primary_text_len)];
    NSTextField *secondary = [NSTextField labelWithString:NativeSdkCefTrayString(metric->secondary_text, metric->secondary_text_len)];
    primary.frame = NSMakeRect(14, 25, 292, 28);
    secondary.frame = NSMakeRect(14, 6, 292, 16);
    primary.font = [NSFont fontWithName:@"Geist Mono" size:20] ?: [NSFont monospacedDigitSystemFontOfSize:20 weight:NSFontWeightMedium];
    secondary.font = [NSFont systemFontOfSize:11];
    secondary.textColor = NSColor.secondaryLabelColor;
    primary.autoresizingMask = NSViewWidthSizable;
    secondary.autoresizingMask = NSViewWidthSizable;
    primary.accessibilityElement = NO;
    secondary.accessibilityElement = NO;
    [row addSubview:primary];
    [row addSubview:secondary];
    row.accessibilityLabel = NativeSdkCefTrayString(metric->accessibility_label, metric->accessibility_label_len);
    row.accessibilityRole = NSAccessibilityGroupRole;
    return row;
}

static NSView *NativeSdkCefTrayChartView(const native_sdk_appkit_tray_chart_row_t *chart) {
    NSView *row = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 320, 58)];
    NSTextField *leading = [NSTextField labelWithString:NativeSdkCefTrayString(chart->leading_caption, chart->leading_caption_len)];
    NSTextField *trailing = [NSTextField labelWithString:NativeSdkCefTrayString(chart->trailing_summary, chart->trailing_summary_len)];
    leading.frame = NSMakeRect(14, 3, 142, 15);
    trailing.frame = NSMakeRect(164, 3, 142, 15);
    trailing.alignment = NSTextAlignmentRight;
    leading.font = [NSFont systemFontOfSize:10];
    trailing.font = [NSFont monospacedDigitSystemFontOfSize:10 weight:NSFontWeightRegular];
    leading.textColor = NSColor.secondaryLabelColor;
    trailing.textColor = NSColor.secondaryLabelColor;
    leading.autoresizingMask = NSViewWidthSizable;
    trailing.autoresizingMask = NSViewMinXMargin;
    leading.accessibilityElement = NO;
    trailing.accessibilityElement = NO;
    NativeSdkCefTrayBarChartView *bars = [[NativeSdkCefTrayBarChartView alloc] initWithFrame:NSMakeRect(14, 21, 292, 32)];
    NSMutableArray<NSNumber *> *values = [NSMutableArray arrayWithCapacity:chart->value_count];
    for (size_t i = 0; i < chart->value_count; i++) [values addObject:@(chart->values[i])];
    bars.values = values;
    bars.minValue = chart->min_value;
    bars.maxValue = chart->max_value;
    bars.autoresizingMask = NSViewWidthSizable;
    bars.accessibilityElement = NO;
    [row addSubview:leading];
    [row addSubview:trailing];
    [row addSubview:bars];
    row.accessibilityLabel = NativeSdkCefTrayString(chart->accessibility_label, chart->accessibility_label_len);
    row.accessibilityRole = NSAccessibilityGroupRole;
    return row;
}

void native_sdk_appkit_update_tray_menu(native_sdk_appkit_host_t *host, uint32_t status_item_id, const uint32_t *item_ids, const char *const *labels, const size_t *label_lens, const int *separators, const int *enabled_flags, const char *const *details, const size_t *detail_lens, const int *roles, const char *const *keys, const size_t *key_lens, const uint32_t *modifiers, size_t count) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    @autoreleasepool {
        NativeSdkChromiumStatusItemEntry *entry = [object statusEntryForId:status_item_id];
        if (!entry) return;
        NSMenu *menu = entry.menu;
        if (menu == nil) {
            menu = [[NSMenu alloc] initWithTitle:@""];
            entry.menu = menu;
        } else {
            [menu removeAllItems];
        }
        menu.autoenablesItems = NO;
        for (size_t i = 0; i < count; i++) {
            if (separators[i]) {
                [menu addItem:[NSMenuItem separatorItem]];
                continue;
            }
            NSString *label = labels[i] ? [[NSString alloc] initWithBytes:labels[i] length:label_lens[i] encoding:NSUTF8StringEncoding] : @"";
            NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:label ?: @""
                                                          action:@selector(trayMenuItemClicked:)
                                                   keyEquivalent:@""];
            item.representedObject = @(i);
            item.tag = (NSInteger)(((uint64_t)status_item_id << 32) | item_ids[i]);
            item.target = object;
            item.enabled = enabled_flags[i] != 0 && (roles[i] == 0 || roles[i] == 4 || roles[i] == 6);
            if (details[i] && detail_lens[i] > 0) {
                NSString *detail = [[NSString alloc] initWithBytes:details[i] length:detail_lens[i] encoding:NSUTF8StringEncoding] ?: @"";
                if (detail.length > 0 && roles[i] != 0) item.title = [NSString stringWithFormat:@"%@ — %@", label ?: @"", detail];
            }
            if (keys[i] && key_lens[i] > 0) {
                NSString *key = [[NSString alloc] initWithBytes:keys[i] length:key_lens[i] encoding:NSUTF8StringEncoding] ?: @"";
                item.keyEquivalent = key.lowercaseString;
                item.keyEquivalentModifierMask = NativeSdkCefTrayModifiers(modifiers[i]);
            }
            [menu addItem:item];
        }
        menu.delegate = object;
        if (entry.activationCommand.length == 0 && entry.alternateActivationCommand.length == 0) entry.item.menu = menu;
    }
}

void native_sdk_appkit_update_tray_rich_rows(native_sdk_appkit_host_t *host, uint32_t status_item_id, const native_sdk_appkit_tray_segmented_row_t *segmented_rows, size_t segmented_count, const native_sdk_appkit_tray_metric_row_t *metric_rows, size_t metric_count, const native_sdk_appkit_tray_chart_row_t *chart_rows, size_t chart_count) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    @autoreleasepool {
        NativeSdkChromiumStatusItemEntry *entry = [object statusEntryForId:status_item_id];
        if (!entry || !entry.menu) return;
        for (size_t i = 0; i < segmented_count; i++) {
            NSMenuItem *item = nil;
            for (NSMenuItem *candidate in entry.menu.itemArray) {
                if ([candidate.representedObject isEqual:@(segmented_rows[i].row_index)]) { item = candidate; break; }
            }
            if (item) {
                item.action = NULL;
                item.target = nil;
                item.view = NativeSdkCefTraySegmentedView(object, status_item_id, segmented_rows[i].options, segmented_rows[i].option_count);
            }
        }
        for (size_t i = 0; i < metric_count; i++) {
            NSMenuItem *item = nil;
            for (NSMenuItem *candidate in entry.menu.itemArray) {
                if ([candidate.representedObject isEqual:@(metric_rows[i].row_index)]) { item = candidate; break; }
            }
            if (item) {
                item.action = NULL;
                item.target = nil;
                item.view = NativeSdkCefTrayMetricView(&metric_rows[i]);
            }
        }
        for (size_t i = 0; i < chart_count; i++) {
            NSMenuItem *item = nil;
            for (NSMenuItem *candidate in entry.menu.itemArray) {
                if ([candidate.representedObject isEqual:@(chart_rows[i].row_index)]) { item = candidate; break; }
            }
            if (item) {
                item.action = NULL;
                item.target = nil;
                item.view = NativeSdkCefTrayChartView(&chart_rows[i]);
            }
        }
    }
}

int native_sdk_appkit_set_window_content_min_size(native_sdk_appkit_host_t *host, uint64_t window_id, double min_width, double min_height) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    NSWindow *window = object.windows[@(window_id)];
    if (!window) return 0;
    // The declared floor is CONTENT size (matches the frame the runtime
    // reasons about); AppKit adds the chrome on top. Axes <= 0 keep
    // AppKit's default minimum for that axis.
    NSSize current = window.contentMinSize;
    window.contentMinSize = NSMakeSize(min_width > 0 ? min_width : current.width,
                                       min_height > 0 ? min_height : current.height);
    return 1;
}

void native_sdk_appkit_update_tray_title(native_sdk_appkit_host_t *host, uint32_t status_item_id, const char *title, size_t title_len) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    @autoreleasepool {
        NativeSdkChromiumStatusItemEntry *entry = [object statusEntryForId:status_item_id];
        if (!entry) return;
        NSString *value = title && title_len > 0 ? ([[NSString alloc] initWithBytes:title length:title_len encoding:NSUTF8StringEncoding] ?: @"") : @"";
        NativeSdkCefApplyTrayPresentation(
            object,
            entry,
            value,
            entry.presentationWidth,
            entry.presentationTone,
            entry.presentationIconOpacity,
            entry.presentationMonospaced,
            entry.presentationFontSize,
            entry.presentationFontWeight
        );
    }
}

void native_sdk_appkit_update_tray_presentation(native_sdk_appkit_host_t *host, uint32_t status_item_id, const char *title, size_t title_len, double width, int tone, double icon_opacity, int monospaced, double font_size, int font_weight) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    @autoreleasepool {
        NativeSdkChromiumStatusItemEntry *entry = [object statusEntryForId:status_item_id];
        if (!entry) return;
        NSString *value = title ? ([[NSString alloc] initWithBytes:title length:title_len encoding:NSUTF8StringEncoding] ?: @"") : @"";
        NativeSdkCefApplyTrayPresentation(object, entry, value, width, tone, icon_opacity, monospaced != 0, font_size, font_weight);
    }
}

void native_sdk_appkit_remove_tray(native_sdk_appkit_host_t *host, uint32_t status_item_id) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    NSNumber *key = @(status_item_id);
    NativeSdkChromiumStatusItemEntry *entry = object.statusItems[key];
    if (!entry) return;
    [[NSStatusBar systemStatusBar] removeStatusItem:entry.item];
    [object.statusItems removeObjectForKey:key];
}

/* Dock icon entry points, CEF engine: the Chromium shell is still a
 * macOS app with a Dock tile, so the dev-run icon path (including the
 * Debug-only masked render of raw image sources) applies here exactly
 * as under the system host. The rgba form copies the caller's
 * straight-alpha rows into a rep the image owns (the caller frees its
 * buffer on return); only the NSApp adoption needs the main queue. */
void native_sdk_appkit_set_dock_icon_rgba(native_sdk_appkit_host_t *host, const uint8_t *pixels, size_t width, size_t height) {
    (void)host;
    if (!pixels || width == 0 || height == 0) return;
    @autoreleasepool {
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
                                                                        pixelsWide:(NSInteger)width
                                                                        pixelsHigh:(NSInteger)height
                                                                     bitsPerSample:8
                                                                   samplesPerPixel:4
                                                                          hasAlpha:YES
                                                                          isPlanar:NO
                                                                    colorSpaceName:NSCalibratedRGBColorSpace
                                                                      bitmapFormat:NSBitmapFormatAlphaNonpremultiplied
                                                                       bytesPerRow:0
                                                                      bitsPerPixel:32];
        if (!rep || !rep.bitmapData) return;
        const size_t source_stride = width * 4;
        const size_t dest_stride = (size_t)rep.bytesPerRow;
        unsigned char *dest = rep.bitmapData;
        for (size_t y = 0; y < height; y += 1) {
            memcpy(dest + y * dest_stride, pixels + y * source_stride, source_stride);
        }
        NSImage *icon = [[NSImage alloc] initWithSize:NSMakeSize((CGFloat)width, (CGFloat)height)];
        [icon addRepresentation:rep];
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSApp setApplicationIconImage:icon];
        });
    }
}

void native_sdk_appkit_set_dock_icon_file(native_sdk_appkit_host_t *host, const char *path, size_t path_len) {
    (void)host;
    if (!path || path_len == 0) return;
    @autoreleasepool {
        NSString *pathString = [[NSString alloc] initWithBytes:path length:path_len encoding:NSUTF8StringEncoding];
        if (pathString.length == 0) return;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSImage *icon = [[NSImage alloc] initWithContentsOfFile:pathString];
            if (!icon) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                [NSApp setApplicationIconImage:icon];
            });
        });
    }
}

void native_sdk_appkit_set_tray_callback(native_sdk_appkit_host_t *host, native_sdk_appkit_tray_callback_t callback, void *context) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    object.trayCallback = callback;
    object.trayContext = context;
}

int native_sdk_appkit_audio_capture_start(native_sdk_appkit_host_t *host, int source, uint32_t sample_rate, uint8_t channels, native_sdk_appkit_audio_capture_push_t callback, void *context) {
    (void)host;
    (void)source;
    (void)sample_rate;
    (void)channels;
    (void)callback;
    (void)context;
    return 0;
}

int native_sdk_appkit_audio_capture_stop(native_sdk_appkit_host_t *host, int source) {
    (void)host;
    (void)source;
    return 0;
}

int native_sdk_appkit_audio_capture_supported(native_sdk_appkit_host_t *host, int source) {
    (void)host;
    (void)source;
    return 0;
}

/* Native context menu, CEF engine: same NSMenu presentation as the
 * system-engine host, anchored to the window content view (gpu-surface
 * views are system-engine-only, so `label` resolves to the window). */
int native_sdk_appkit_show_context_menu(native_sdk_appkit_host_t *host, uint64_t window_id, const char *label, size_t label_len, double x, double y, uint64_t token, const native_sdk_appkit_context_menu_item_t *items, size_t count) {
    NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
    NSWindow *window = object.windows[@(window_id)] ?: (window_id == 1 ? object.window : nil);
    NSView *view = window.contentView;
    if (!view || count == 0) return 0;

    NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
    menu.autoenablesItems = NO;
    NativeSdkChromiumContextMenuTarget *target = [[NativeSdkChromiumContextMenuTarget alloc] init];
    for (size_t index = 0; index < count; index += 1) {
        const native_sdk_appkit_context_menu_item_t item = items[index];
        if (item.separator) {
            [menu addItem:[NSMenuItem separatorItem]];
            continue;
        }
        NSString *title = item.label ? [[NSString alloc] initWithBytes:item.label length:item.label_len encoding:NSUTF8StringEncoding] : @"";
        NSMenuItem *menuItem = [[NSMenuItem alloc] initWithTitle:title ?: @"" action:@selector(contextMenuItemClicked:) keyEquivalent:@""];
        menuItem.target = target;
        menuItem.enabled = item.enabled != 0;
        menuItem.representedObject = @(item.item_id);
        [menu addItem:menuItem];
    }

    NSString *eventLabel = label ? [[NSString alloc] initWithBytes:label length:label_len encoding:NSUTF8StringEncoding] : @"";
    NSPoint location = NSMakePoint(x, view.isFlipped ? y : view.bounds.size.height - y);
    __weak NativeSdkChromiumHost *weakSelf = object;
    dispatch_async(dispatch_get_main_queue(), ^{
        NativeSdkChromiumHost *presentSelf = weakSelf;
        if (!presentSelf) return;
        [menu popUpMenuPositioningItem:nil atLocation:location inView:view];
        dispatch_async(dispatch_get_main_queue(), ^{
            NativeSdkChromiumHost *emitSelf = weakSelf;
            if (!emitSelf) return;
            const char *labelBytes = eventLabel.UTF8String ?: "";
            [emitSelf emitEvent:(native_sdk_appkit_event_t){
                .kind = NATIVE_SDK_APPKIT_EVENT_CONTEXT_MENU_ACTION,
                .window_id = window_id,
                .view_label = labelBytes,
                .view_label_len = [eventLabel lengthOfBytesUsingEncoding:NSUTF8StringEncoding],
                .widget_id = token,
                .menu_item_id = target.selectedItemId,
            }];
        });
    });
    return 1;
}
