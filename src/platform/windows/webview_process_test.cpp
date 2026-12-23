/* Engine process exits in the Windows host, against a real (hidden)
 * WebView. The production host is compiled in, so this drives the same
 * code apps run:
 *
 *  1. A renderer crash reaches the app once, as a content exit with its
 *     reason and exit code, and a reload brings the document back.
 *  2. Ending the browser process reaches the app as a browser exit. The
 *     controller is gone, and a reload waits for the old browser process to
 *     release the user data folder before it relaunches the engine and
 *     reloads the declared source.
 *  3. An engine that cannot start (the runtime folder override names a
 *     missing folder) reports launch_failed with the HRESULT and leaves
 *     the view in place, and a later reload starts it.
 *  4. A controller closed behind the host's back lets the browser shut
 *     down normally, which raises no ProcessFailed. The host still reports
 *     one browser exit, reason exited, and a reload relaunches the engine.
 *  5. With a second view keeping the browser process alive, closing the
 *     main view's controller raises nothing at all. The host goes on
 *     holding it, and a reload notices the closed controller and starts a
 *     replacement at once.
 *  6. When the browser those two views share crashes, each reports once.
 *     A reload of one view whose report is still queued leaves recovery to
 *     that report instead of relaunching before the browser has released
 *     the profile folder, and both views come back.
 *
 * The browser exits in 2 and 3 raise both ProcessFailed and
 * BrowserProcessExited; the exit count checks that each reports once.
 *
 * No app callback may run while a WebView2 callback is on the stack. A
 * watchdog names the phase that stalled. */
#include "webview2_host.cpp"

namespace {

template <> struct WebView2HandlerIid<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler> {
    static const GUID &value() { return IID_ICoreWebView2CallDevToolsProtocolMethodCompletedHandler; }
};

enum Phase {
    kPhaseFirstLoad,
    kPhaseRendererExit,
    kPhaseRendererReload,
    kPhaseBrowserExit,
    kPhaseRelaunch,
    kPhaseSecondBrowserExit,
    kPhaseLaunchFailure,
    kPhaseLaunchRetry,
    kPhaseClosedController,
    kPhaseClosedControllerReload,
    kPhaseSideView,
    kPhaseSharedBrowserClose,
    kPhaseSharedBrowserReload,
    kPhaseSharedCrash,
    kPhaseSharedRecovery,
    kPhaseDone,
};
const char *const kPhaseNames[] = {
    "waiting for the first document",
    "waiting for the renderer exit",
    "waiting for the reloaded document",
    "waiting for the browser exit",
    "waiting for the relaunched engine's document",
    "waiting for the second browser exit",
    "waiting for the launch failure",
    "waiting for the retried engine's document",
    "waiting for the closed controller's report",
    "waiting for the document after the closed controller",
    "waiting for the side view's engine",
    "waiting to reload the closed main view",
    "waiting for the document after the shared-browser reload",
    "waiting for both views' crash reports",
    "waiting for both views to come back after the crash",
    "done",
};

std::atomic<int> phase{kPhaseFirstLoad};
Host *fixture = nullptr;
int loads = 0;
int exits = 0;
uint64_t first_generation = 0;
uint64_t closed_generation = 0;
uint64_t crash_main_generation = 0;
uint64_t crash_side_generation = 0;
bool main_crash_reported = false;
bool side_crash_reported = false;
/* WebView2Loader reads this override on every environment creation. */
const wchar_t kRuntimeFolderVariable[] = L"WEBVIEW2_BROWSER_EXECUTABLE_FOLDER";

void require(bool condition, const char *message) {
    if (condition) return;
    fprintf(stderr, "FAIL (%s): %s\n", kPhaseNames[phase.load()], message);
    ExitProcess(1);
}

void requireOutsideWebViewCallbacks() {
    require(fixture->webview_callback_depth == 0, "an app callback ran inside a WebView2 callback");
}

ChildWebView &view(const char *label) {
    auto found = fixture->webviews.find(webViewKey(1, label));
    require(found != fixture->webviews.end(), "view exists");
    return found->second;
}

void crashRenderer() {
    ChildWebView &main = view("main");
    require(main.webview != nullptr, "main engine is live");
    require(SUCCEEDED(main.webview->CallDevToolsProtocolMethod(L"Page.crash", L"{}",
        Callback<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler>(
            [](HRESULT, LPCWSTR) -> HRESULT { return S_OK; }).Get())), "crash the renderer");
}

void endBrowserProcess() {
    ChildWebView &main = view("main");
    UINT32 browser_pid = 0;
    require(SUCCEEDED(main.webview->get_BrowserProcessId(&browser_pid)) && browser_pid != 0, "browser process id");
    HANDLE browser = OpenProcess(PROCESS_TERMINATE, FALSE, browser_pid);
    require(browser != nullptr, "open the browser process");
    require(TerminateProcess(browser, 1) != 0, "end the browser process");
    CloseHandle(browser);
}

/* Close the main view's controller without telling the host, as WebView2
 * does when it closes one on its own. */
void closeMainControllerBehindTheHost() {
    ChildWebView &main = view("main");
    require(main.controller != nullptr, "main controller is live");
    closed_generation = main.engine_generation;
    require(SUCCEEDED(main.controller->Close()), "close the main controller");
}

VOID CALLBACK reloadClosedMainView(HWND, UINT, UINT_PTR timer, DWORD) {
    KillTimer(nullptr, timer);
    requireOutsideWebViewCallbacks();
    ChildWebView &main = view("main");
    require(main.controller != nullptr && main.engine_generation == closed_generation, "no report for a controller closed while the browser serves another view");
    phase.store(kPhaseSharedBrowserReload);
    require(native_sdk_windows_reload_webview(fixture, 1, "main", 4) == 1, "reload the closed main view");
    require(main.creating && main.engine_generation != closed_generation, "the reload relaunched the closed engine at once");
}

VOID CALLBACK pollSideRecovered(HWND, UINT, UINT_PTR timer, DWORD) {
    requireOutsideWebViewCallbacks();
    ChildWebView &side = view("side");
    if (side.controller == nullptr) return;
    KillTimer(nullptr, timer);
    require(side.engine_generation != crash_side_generation, "the side view relaunched after the crash");
    BOOL visible = TRUE;
    require(SUCCEEDED(side.controller->get_IsVisible(&visible)) && !visible, "the relaunched engine stays hidden");
    require(!(GetWindowLongPtrW(side.hwnd, GWL_STYLE) & WS_VISIBLE), "hidden HWND does not cover the title bar");
    phase.store(kPhaseDone);
    native_sdk_windows_stop(fixture);
}

VOID CALLBACK pollSideView(HWND, UINT, UINT_PTR timer, DWORD) {
    requireOutsideWebViewCallbacks();
    ChildWebView &side = view("side");
    if (side.creating || side.controller == nullptr) return;
    KillTimer(nullptr, timer);
    phase.store(kPhaseSharedBrowserClose);
    closeMainControllerBehindTheHost();
    require(SetTimer(nullptr, 0, 1000, reloadClosedMainView) != 0, "reload timer");
}

void bridge(void *, uint64_t window_id,
            const char *label, size_t label_len,
            const char *message, size_t message_len,
            const char *, size_t) {
    requireOutsideWebViewCallbacks();
    require(window_id == 1 && std::string(label, label_len) == "main", "view identity");
    require(std::string(message, message_len) == "loaded", "message");
    loads += 1;
    switch (phase.load()) {
        case kPhaseFirstLoad:
            require(loads == 1, "one first document");
            first_generation = view("main").engine_generation;
            phase.store(kPhaseRendererExit);
            crashRenderer();
            break;
        case kPhaseRendererReload:
            require(loads == 2, "the reload loaded the document once");
            require(view("main").engine_generation == first_generation, "a renderer exit keeps the engine");
            phase.store(kPhaseBrowserExit);
            endBrowserProcess();
            break;
        case kPhaseRelaunch: {
            require(loads == 3, "the relaunched engine loaded the document once");
            ChildWebView &main = view("main");
            require(main.relaunched && main.engine_generation != first_generation, "a browser exit replaced the engine");
            /* The next relaunch cannot start: no runtime in that folder. */
            wchar_t missing[MAX_PATH] = {};
            require(GetTempPathW(MAX_PATH, missing) > 0, "temp folder");
            wcscat_s(missing, L"native-sdk-missing-webview2-runtime");
            require(SetEnvironmentVariableW(kRuntimeFolderVariable, missing) != 0, "set the runtime folder override");
            phase.store(kPhaseSecondBrowserExit);
            endBrowserProcess();
            break;
        }
        case kPhaseLaunchRetry:
            require(loads == 4, "the retried engine loaded the document once");
            require(view("main").creating == false && view("main").webview != nullptr, "the retried engine is live");
            phase.store(kPhaseClosedController);
            closeMainControllerBehindTheHost();
            break;
        case kPhaseClosedControllerReload:
            require(loads == 5, "the engine relaunched after the closed controller loaded the document once");
            require(view("main").engine_generation != closed_generation, "the closed controller's engine was replaced");
            /* A second view keeps the browser process alive. */
            phase.store(kPhaseSideView);
            require(native_sdk_windows_create_webview(fixture, 1, "side", 4, "about:blank", 11, 0, 0, 80, 60, 1, 0, 0) == 1, "create the side view");
            require(SetTimer(nullptr, 0, 50, pollSideView) != 0, "side view poll timer");
            break;
        case kPhaseSharedBrowserReload: {
            require(loads == 6, "the reload after the shared-browser close loaded the document once");
            ChildWebView &side = view("side");
            BOOL visible = FALSE;
            require(side.controller != nullptr && SUCCEEDED(side.controller->get_IsVisible(&visible)), "the side view's engine stays live");
            require(native_sdk_windows_set_view_visible(fixture, 1, "side", 4, 0) == 1, "hide before the browser exits");
            phase.store(kPhaseSharedCrash);
            crash_main_generation = view("main").engine_generation;
            crash_side_generation = side.engine_generation;
            endBrowserProcess();
            break;
        }
        case kPhaseSharedRecovery:
            require(loads == 7, "the main view came back once after the crash");
            require(view("main").engine_generation != crash_main_generation, "the main view relaunched after the crash");
            require(SetTimer(nullptr, 0, 50, pollSideRecovered) != 0, "side recovery poll timer");
            break;
        default:
            require(false, "an unexpected document load");
    }
}

void event(void *, const WindowsEvent *incoming) {
    requireOutsideWebViewCallbacks();
    switch (incoming->kind) {
        case kStart: {
            KillTimer(fixture->windows.find(1)->second.hwnd, kFrameTimerId);
            const char html[] = "<!doctype html><title>Process Test</title><script>chrome.webview.postMessage('loaded')</script>";
            require(native_sdk_windows_load_window_webview(
                fixture, 1, html, sizeof(html) - 1, 0,
                nullptr, 0, nullptr, 0, nullptr, 0, 0) == 1, "load WebView");
            break;
        }
        case kWebViewProcessGone: {
            exits += 1;
            const std::string label(incoming->view_label, incoming->view_label_len);
            require(incoming->window_id == 1, "exit window identity");
            if (phase.load() == kPhaseRendererExit) {
                require(label == "main", "renderer exit view identity");
                require(incoming->process_gone_process == kWebViewProcessContent, "a renderer exit is a content exit");
                require(incoming->process_gone_reason == kWebViewGoneCrashed, "a renderer crash reports crashed");
                require(incoming->has_process_code != 0, "a renderer exit carries its exit code");
                require(view("main").webview != nullptr, "the engine survives a renderer exit");
                phase.store(kPhaseRendererReload);
                require(native_sdk_windows_reload_webview(fixture, 1, "main", 4) == 1, "reload after the renderer exit");
            } else if (phase.load() == kPhaseBrowserExit) {
                require(label == "main", "browser exit view identity");
                require(incoming->process_gone_process == kWebViewProcessBrowser, "a browser exit is a browser exit");
                require(incoming->has_process_code != 0, "a browser exit carries its exit code");
                ChildWebView &main = view("main");
                require(main.controller == nullptr && main.webview == nullptr && !main.creating, "a browser exit closed the controller");
                require(main.hwnd != nullptr, "the view stays in place");
                phase.store(kPhaseRelaunch);
                require(native_sdk_windows_reload_webview(fixture, 1, "main", 4) == 1, "reload after the browser exit");
                require(main.creating || main.relaunch_requested, "the reload relaunches now or after the release");
            } else if (phase.load() == kPhaseSecondBrowserExit) {
                require(label == "main" && incoming->process_gone_process == kWebViewProcessBrowser, "the second browser exit");
                phase.store(kPhaseLaunchFailure);
                require(native_sdk_windows_reload_webview(fixture, 1, "main", 4) == 1, "reload into the failing launch");
            } else if (phase.load() == kPhaseLaunchFailure) {
                require(label == "main", "launch failure view identity");
                require(incoming->process_gone_process == kWebViewProcessBrowser, "a failed launch is a browser exit");
                require(incoming->process_gone_reason == kWebViewGoneLaunchFailed, "a failed launch reports launch_failed");
                require(incoming->has_process_code != 0 && incoming->process_code != 0, "a failed launch carries its HRESULT");
                ChildWebView &main = view("main");
                require(main.hwnd != nullptr && main.controller == nullptr && !main.creating, "the failed view stays in place");
                require(SetEnvironmentVariableW(kRuntimeFolderVariable, nullptr) != 0, "clear the runtime folder override");
                phase.store(kPhaseLaunchRetry);
                require(native_sdk_windows_reload_webview(fixture, 1, "main", 4) == 1, "retry the failed launch");
            } else if (phase.load() == kPhaseClosedController) {
                require(label == "main", "closed controller view identity");
                require(incoming->process_gone_process == kWebViewProcessBrowser, "a closed controller reports a browser exit");
                require(incoming->process_gone_reason == kWebViewGoneExited, "a normal browser shutdown reports exited");
                require(incoming->has_process_code == 0, "a normal browser shutdown has no exit code");
                ChildWebView &main = view("main");
                require(main.controller == nullptr && main.webview == nullptr && !main.creating, "the host dropped the closed controller");
                require(main.browser_released && main.engine_generation == closed_generation, "the report came with the browser's release");
                phase.store(kPhaseClosedControllerReload);
                require(native_sdk_windows_reload_webview(fixture, 1, "main", 4) == 1, "reload after the closed controller");
                require(main.creating, "the released browser lets the reload relaunch at once");
            } else if (phase.load() == kPhaseSharedCrash) {
                require(incoming->process_gone_process == kWebViewProcessBrowser, "a crash of the shared browser is a browser exit");
                const bool is_main = label == "main";
                require(is_main || label == "side", "crash report view identity");
                bool &reported = is_main ? main_crash_reported : side_crash_reported;
                require(!reported, "each view reports the crash once");
                reported = true;
                const bool peer_reported = is_main ? side_crash_reported : main_crash_reported;
                if (!peer_reported) {
                    /* The peer's report is still on its way, and its
                     * controller may already be closed. Reloading it now must
                     * leave the recovery to that report, not relaunch before
                     * the crashed browser has released the profile folder. */
                    const std::string peer = is_main ? "side" : "main";
                    const uint64_t peer_generation = is_main ? crash_side_generation : crash_main_generation;
                    require(native_sdk_windows_reload_webview(fixture, 1, peer.c_str(), peer.size()) == 1, "reload the peer before its report");
                    require(view(peer.c_str()).engine_generation == peer_generation && !view(peer.c_str()).creating, "a reload before the crash report leaves recovery to the report");
                }
                require(native_sdk_windows_reload_webview(fixture, 1, label.c_str(), label.size()) == 1, "reload after the crash report");
                if (main_crash_reported && side_crash_reported) phase.store(kPhaseSharedRecovery);
            } else {
                require(false, "an unexpected engine exit");
            }
            break;
        }
        default:
            break;
    }
}

} // namespace

int main() {
    HANDLE finished = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    require(finished != nullptr, "watchdog event");
    std::thread watchdog([finished] {
        if (WaitForSingleObject(finished, 60000) != WAIT_OBJECT_0) {
            fprintf(stderr, "FAIL: stalled %s\n", kPhaseNames[phase.load()]);
            TerminateProcess(GetCurrentProcess(), 1);
        }
    });
    fixture = native_sdk_windows_create(
        "webview-process-test", 20, "WebView Process Test", 20,
        "dev.native-sdk.webview-process-test", sizeof("dev.native-sdk.webview-process-test") - 1,
        nullptr, 0, "main", 4, 0, 0, 320, 240,
        0, 0, 0, 1, 0, 0, 0, 2, 0);
    require(fixture != nullptr, "create host");
    /* Inline documents load as zero://inline, which the navigation policy
     * must allow. */
    const char origins[] = "zero://inline";
    native_sdk_windows_set_security_policy(fixture, origins, sizeof(origins) - 1, nullptr, 0, 0);
    native_sdk_windows_set_bridge_callback(fixture, bridge, nullptr);
    native_sdk_windows_run(fixture, event, nullptr);
    require(phase.load() == kPhaseDone, "the loop finished every phase");
    require(exits == 7, "one exit report per lost engine");
    native_sdk_windows_destroy(fixture);
    SetEvent(finished);
    watchdog.join();
    CloseHandle(finished);
    puts("PASS: Windows WebView engine exits");
    return 0;
}
