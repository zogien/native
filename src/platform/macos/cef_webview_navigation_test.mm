// Drive the production host without a user gesture. Chromium can mark
// consecutive pushState entries as skippable for browser UI navigation.
#import "cef_host.mm"
#include <iterator>

extern "C" native_sdk_update_verify_result_t native_sdk_update_verify_feed(
    const char *, size_t, const char *, size_t, const char *, size_t, const char *, size_t,
    const char *, size_t, const char *, size_t, char *, size_t, char *, size_t, char *, size_t) { abort(); }
extern "C" int native_sdk_install_release_applies(const char *, const char *, const char *, const char *,
    const void *, size_t, uint64_t, const char *) { abort(); }
extern "C" int native_sdk_update_verify_archive(const char *, size_t, uint64_t, const char *, size_t) { abort(); }

static native_sdk_appkit_host_t *host;
static std::string page;
static size_t step;
static const struct {
    const char *fragment;
    bool back, forward;
} expected[] = {
    {"", false, false},
    {"#one", true, false}, {"#two", true, false},
    {"#one", true, true}, {"", false, true},
    {"#one", true, true}, {"#two", true, false},
};

static void require(bool ok, const char *message) {
    if (ok) return;
    fprintf(stderr, "FAIL at CEF history step %zu: %s\n", step, message);
    exit(1);
}

static void advance() {
    if (step == std::size(expected)) {
        native_sdk_appkit_request_stop(host);
    } else if (step <= 2) {
        NativeSdkChromiumHost *object = (__bridge NativeSdkChromiumHost *)host;
        NSString *key = [object webViewKeyForWindow:1 label:@"page"];
        auto browser = object.webviewBrowsers->at(key.UTF8String);
        auto params = CefDictionaryValue::Create();
        params->SetString("expression", std::string("history.pushState({}, '', '") + expected[step].fragment + "')");
        params->SetBool("userGesture", false);
        require(browser->GetHost()->ExecuteDevToolsMethod(0, "Runtime.evaluate", params) > 0, "pushState");
    } else {
        const int action = step <= 4 ? NATIVE_SDK_GO_BACK : NATIVE_SDK_GO_FORWARD;
        require(native_sdk_appkit_webview_action(host, 1, "page", 4, action), "history action");
    }
}

static void observe(void *, const native_sdk_appkit_event_t *event) {
    if (event->kind == NATIVE_SDK_APPKIT_EVENT_START) {
        require(native_sdk_appkit_create_webview(host, 1, "page", 4, page.data(), page.size(),
            0, 0, 400, 300, 1, 0, 0), "create child");
    }
    if (event->kind != NATIVE_SDK_APPKIT_EVENT_WEBVIEW_NAVIGATION) return;
    require(event->window_id == 1 && std::string(event->view_label, event->view_label_len) == "page", "child identity");
    const std::string url(event->webview_url, event->webview_url_len);
    require(!event->webview_error_reason && event->webview_loading, "404 page with outstanding image");
    if (url.empty()) return;
    if (step && url == page + expected[step - 1].fragment &&
        event->can_go_back == expected[step - 1].back && event->can_go_forward == expected[step - 1].forward) return;
    require(step < std::size(expected), "extra history change");
    const auto &entry = expected[step];
    fprintf(stderr, "CEF history step %zu: %s back=%d forward=%d\n", step, url.c_str(), event->can_go_back, event->can_go_forward);
    require(url == page + entry.fragment && event->can_go_back == entry.back && event->can_go_forward == entry.forward,
        "one history entry per action with matching flags");
    ++step;
    dispatch_async(dispatch_get_main_queue(), ^{ advance(); });
}

int main(int argc, char **argv) {
    native_sdk_cef_run_child_process();
    require(argc >= 3, "expected a loopback origin and profile directory");
    // Drain setup objects while CEF is live. The host owns the message
    // loop and shuts the framework down before returning from run.
    const char *origins[] = {argv[1]};
    const native_sdk_webview_policy_t policy = {"page", origins, 1, {}};
    @autoreleasepool {
        page = std::string(argv[1]) + "/a";
        native_sdk_appkit_set_web_profile(argv[2], strlen(argv[2]), 1, nullptr);
        const char bundle[] = "dev.native-sdk.cef-history";
        host = native_sdk_appkit_create("history", 7, "History", 7, "", 0, "", 0, 1, 0, 0,
            "History", 7, bundle, sizeof(bundle) - 1, "", 0, "main", 4, 0, 0, 640, 480, 0, 0, 0, 1, 0, 2, 0);
        require(host, "create host");
        native_sdk_appkit_set_webview_security(host, &policy, 1);
    }
    native_sdk_appkit_run(host, observe, nullptr);
    native_sdk_appkit_destroy(host);
    require(step == std::size(expected), "all steps completed");
    return 0;
}
