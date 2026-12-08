/* The app settings every WebView in the Windows host gets, against real
 * (hidden) WebViews. The production host is compiled in:
 *
 *  1. With browser shortcuts off and the "edit" context menu (a release
 *     build whose manifest turns both down), a WebView has DevTools,
 *     browser shortcuts, page zoom, pinch zoom, swipe navigation and the
 *     status bar off. Right-clicks (sent through DevTools Protocol input)
 *     find no browser item and no Inspect, and keep Copy, Paste and Select
 *     all in an input, Copy link on a link, Copy image on an image and
 *     Copy on a selection. A menu opens only when an item is left (on the
 *     runtime measured, none is on the page).
 *  2. With the manifest's defaults in a release build, a second WebView
 *     keeps browser shortcuts and WebView2's own context menu (Reload is
 *     there and the host leaves the menu alone), and has DevTools, zoom,
 *     swipe navigation and the status bar off; its menu has no Inspect.
 *  3. With inspection, zoom and swipe navigation on (a Debug build whose
 *     manifest turns zoom and swipe on), a third WebView has all three on
 *     and its menu keeps Inspect.
 *  4. With the "none" context menu, a fourth WebView has WebView2's
 *     default menus off.
 *
 * The menus' other items depend on the runtime, so they are not pinned.
 * Browser shortcuts themselves need real keyboard input, which this test
 * cannot send without the foreground; isDevToolsShortcut and zoomShortcut
 * are checked directly instead. A watchdog names the phase that stalled. */
#include "webview2_host.cpp"

namespace {

template <> struct WebView2HandlerIid<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler> {
    static const GUID &value() { return IID_ICoreWebView2CallDevToolsProtocolMethodCompletedHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2ExecuteScriptCompletedHandler> {
    static const GUID &value() { return IID_ICoreWebView2ExecuteScriptCompletedHandler; }
};

enum Phase {
    kPhaseFirstLoad,
    kPhaseEditMenus,
    kPhaseBrowserView,
    kPhaseBrowserMenu,
    kPhaseInspectView,
    kPhaseInspectMenu,
    kPhaseNoMenuView,
    kPhaseDone,
};
const char *const kPhaseNames[] = {
    "waiting for the first document",
    "right-clicking the edit-menu view",
    "waiting for the default view's engine",
    "right-clicking the default view",
    "waiting for the inspectable view's engine",
    "right-clicking the inspectable view",
    "waiting for the menu-less view's engine",
    "done",
};

std::atomic<int> phase{kPhaseFirstLoad};
Host *fixture = nullptr;

void require(bool condition, const char *message) {
    if (condition) return;
    fprintf(stderr, "FAIL (%s): %s\n", kPhaseNames[phase.load()], message);
    ExitProcess(1);
}

ChildWebView &view(const char *label) {
    auto found = fixture->webviews.find(webViewKey(1, label));
    require(found != fixture->webviews.end(), "view exists");
    return found->second;
}

struct Settings {
    BOOL dev_tools = -1, menus = -1, zoom = -1, status_bar = -1, shortcuts = -1, pinch = -1, swipe = -1;
};

Settings readSettings(ICoreWebView2 *webview) {
    Settings out;
    ComPtr<ICoreWebView2Settings> settings;
    require(SUCCEEDED(webview->get_Settings(&settings)) && settings, "settings");
    settings->get_AreDevToolsEnabled(&out.dev_tools);
    settings->get_AreDefaultContextMenusEnabled(&out.menus);
    settings->get_IsZoomControlEnabled(&out.zoom);
    settings->get_IsStatusBarEnabled(&out.status_bar);
    ComPtr<ICoreWebView2Settings3> shortcuts;
    require(SUCCEEDED(settings->QueryInterface(IID_ICoreWebView2Settings3, reinterpret_cast<void **>(shortcuts.GetAddressOf()))) && shortcuts, "settings 3");
    shortcuts->get_AreBrowserAcceleratorKeysEnabled(&out.shortcuts);
    ComPtr<ICoreWebView2Settings5> pinch;
    require(SUCCEEDED(settings->QueryInterface(IID_ICoreWebView2Settings5, reinterpret_cast<void **>(pinch.GetAddressOf()))) && pinch, "settings 5");
    pinch->get_IsPinchZoomEnabled(&out.pinch);
    ComPtr<ICoreWebView2Settings6> swipe;
    require(SUCCEEDED(settings->QueryInterface(IID_ICoreWebView2Settings6, reinterpret_cast<void **>(swipe.GetAddressOf()))) && swipe, "settings 6");
    swipe->get_IsSwipeNavigationEnabled(&out.swipe);
    return out;
}

/* One right-click and what the menu the app shows must have. The full
 * list depends on the WebView2 runtime, so the menu is checked for the
 * required items and the forbidden ones. An "edit" menu is also checked
 * for no item the host counts as a browser one, for tidy separators, and
 * for opening only when something is left; a "browser" menu for the host
 * leaving it alone. */
struct Click {
    const char *label;
    const wchar_t *before;
    int x;
    int y;
    std::vector<std::wstring> required;
    std::vector<std::wstring> forbidden;
    bool edit = false;
};
std::vector<Click> clicks;
size_t next_click = 0;

void rightClick() {
    const Click &click = clicks[next_click];
    ICoreWebView2 *webview = view(click.label).webview.Get();
    require(SUCCEEDED(webview->ExecuteScript(click.before, Callback<ICoreWebView2ExecuteScriptCompletedHandler>(
        [webview, x = click.x, y = click.y](HRESULT, LPCWSTR) -> HRESULT {
            for (const wchar_t *type : {L"mousePressed", L"mouseReleased"}) {
                wchar_t params[256];
                swprintf(params, 256, L"{\"type\":\"%ls\",\"x\":%d,\"y\":%d,\"button\":\"right\",\"buttons\":2,\"clickCount\":1}", type, x, y);
                webview->CallDevToolsProtocolMethod(L"Input.dispatchMouseEvent", params,
                    Callback<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler>([](HRESULT, LPCWSTR) -> HRESULT { return S_OK; }).Get());
            }
            return S_OK;
        }).Get())), "run the script before the click");
}

VOID CALLBACK clickNext(HWND, UINT, UINT_PTR timer, DWORD) {
    KillTimer(nullptr, timer);
    rightClick();
}

std::vector<std::wstring> itemNames(ICoreWebView2ContextMenuItemCollection *items) {
    std::vector<std::wstring> names;
    UINT32 count = 0;
    require(SUCCEEDED(items->get_Count(&count)), "item count");
    for (UINT32 index = 0; index < count; ++index) {
        ComPtr<ICoreWebView2ContextMenuItem> item;
        require(SUCCEEDED(items->GetValueAtIndex(index, &item)) && item, "item");
        COREWEBVIEW2_CONTEXT_MENU_ITEM_KIND kind = COREWEBVIEW2_CONTEXT_MENU_ITEM_KIND_COMMAND;
        item->get_Kind(&kind);
        LPWSTR name = nullptr;
        item->get_Name(&name);
        names.push_back(kind == COREWEBVIEW2_CONTEXT_MENU_ITEM_KIND_SEPARATOR ? L"" : (name ? name : L"?"));
        if (name) CoTaskMemFree(name);
    }
    return names;
}

bool contains(const std::vector<std::wstring> &names, const wchar_t *name) {
    for (const std::wstring &candidate : names) {
        if (candidate == name) return true;
    }
    return false;
}

/* The next view to create: its label, the app settings a build and
 * manifest would hand the host for it, and the phase that waits for it. */
struct NextView {
    const char *label;
    int inspection, browser_shortcuts, context_menu, zoom, swipe;
    Phase waiting;
};
NextView next_view;

VOID CALLBACK pollView(HWND, UINT, UINT_PTR timer, DWORD);

VOID CALLBACK createView(HWND, UINT, UINT_PTR timer, DWORD) {
    KillTimer(nullptr, timer);
    phase.store(next_view.waiting);
    native_sdk_windows_set_webview_features(fixture, next_view.inspection, next_view.browser_shortcuts, next_view.context_menu, next_view.zoom, next_view.swipe);
    require(native_sdk_windows_create_webview(fixture, 1, next_view.label, strlen(next_view.label), "about:blank", 11, 0, 0, 160, 120, 1, 0, 0) == 1, "create the view");
    require(SetTimer(nullptr, 0, 50, pollView) != 0, "view poll timer");
}

void startView(NextView next) {
    next_view = next;
    require(SetTimer(nullptr, 0, 50, createView) != 0, "view timer");
}

/* Registered after the host's own handler, so it sees the menu the app
 * shows. It shows none itself. */
void watchMenus(const char *label) {
    ComPtr<ICoreWebView2_11> webview;
    require(SUCCEEDED(view(label).webview->QueryInterface(IID_ICoreWebView2_11, reinterpret_cast<void **>(webview.GetAddressOf()))) && webview, "ICoreWebView2_11");
    EventRegistrationToken token = {};
    require(SUCCEEDED(webview->add_ContextMenuRequested(Callback<ICoreWebView2ContextMenuRequestedEventHandler>(
        [](ICoreWebView2 *, ICoreWebView2ContextMenuRequestedEventArgs *args) -> HRESULT {
            require(next_click < clicks.size(), "a context menu for a click");
            const Click &click = clicks[next_click];
            ComPtr<ICoreWebView2ContextMenuItemCollection> items;
            require(SUCCEEDED(args->get_MenuItems(&items)) && items, "menu items");
            const std::vector<std::wstring> names = itemNames(items.Get());
            BOOL handled = FALSE;
            args->get_Handled(&handled);
            bool kept = click.edit ? names.empty() == (handled == TRUE) : handled == FALSE;
            for (const std::wstring &name : click.required) {
                if (!contains(names, name.c_str())) kept = false;
            }
            for (const std::wstring &name : click.forbidden) {
                if (contains(names, name.c_str())) kept = false;
            }
            for (size_t index = 0; click.edit && index < names.size(); ++index) {
                const bool edge = index == 0 || index + 1 == names.size();
                if (names[index].empty() && (edge || names[index - 1].empty())) kept = false;
                if (!names[index].empty() && isBrowserContextMenuItem(names[index].c_str(), -1, false)) kept = false;
            }
            if (!kept) {
                fprintf(stderr, "click %zu on %s left:", next_click, click.label);
                for (const std::wstring &name : names) fprintf(stderr, " [%s]", narrow(name).c_str());
                fprintf(stderr, " handled=%d\n", handled);
                require(false, "the menu has the items the app's setting keeps");
            }
            args->put_Handled(TRUE);
            next_click += 1;
            if (next_click < clicks.size()) {
                require(SetTimer(nullptr, 0, 50, clickNext) != 0, "next click timer");
                return S_OK;
            }
            switch (phase.load()) {
                case kPhaseEditMenus:
                    startView({"default", 0, 1, kWebViewContextMenuBrowser, 0, 0, kPhaseBrowserView});
                    break;
                case kPhaseBrowserMenu:
                    startView({"inspect", 1, 1, kWebViewContextMenuBrowser, 1, 1, kPhaseInspectView});
                    break;
                default:
                    startView({"nomenu", 0, 1, kWebViewContextMenuNone, 0, 0, kPhaseNoMenuView});
                    break;
            }
            return S_OK;
        }).Get(), &token)), "watch context menus");
}

void clickView(const char *label, Phase clicking, std::vector<Click> view_clicks) {
    phase.store(clicking);
    watchMenus(label);
    clicks = std::move(view_clicks);
    next_click = 0;
    require(SetTimer(nullptr, 0, 50, clickNext) != 0, "click timer");
}

VOID CALLBACK pollView(HWND, UINT, UINT_PTR timer, DWORD) {
    ChildWebView &created = view(next_view.label);
    if (created.creating || created.webview == nullptr) return;
    KillTimer(nullptr, timer);
    const Settings settings = readSettings(created.webview.Get());
    require(settings.status_bar == FALSE, "no status bar");
    switch (phase.load()) {
        case kPhaseBrowserView:
            require(settings.dev_tools == FALSE, "a release build has no DevTools");
            require(settings.shortcuts == TRUE && settings.menus == TRUE, "browser shortcuts and the browser menu stay by default");
            require(settings.zoom == FALSE && settings.pinch == FALSE && settings.swipe == FALSE, "zoom and swipe navigation stay off by default");
            clickView("default", kPhaseBrowserMenu, {{"default", L"0", 80, 60, {L"reload"}, {L"inspectElement"}}});
            break;
        case kPhaseInspectView:
            require(settings.dev_tools == TRUE, "an inspectable build keeps DevTools");
            require(settings.shortcuts == TRUE && settings.menus == TRUE, "browser shortcuts and the browser menu stay");
            require(settings.zoom == TRUE && settings.pinch == TRUE, "zoom turned on allows Ctrl+wheel and pinch");
            require(settings.swipe == TRUE, "swipe navigation turned on");
            clickView("inspect", kPhaseInspectMenu, {{"inspect", L"0", 80, 60, {L"reload", L"inspectElement"}, {}}});
            break;
        default:
            require(settings.menus == FALSE, "the none menu turns WebView2's menus off");
            require(settings.shortcuts == TRUE, "browser shortcuts stay");
            phase.store(kPhaseDone);
            native_sdk_windows_stop(fixture);
            break;
    }
}

void bridge(void *, uint64_t window_id, const char *label, size_t label_len, const char *message, size_t message_len, const char *, size_t) {
    require(window_id == 1 && std::string(label, label_len) == "main", "view identity");
    require(std::string(message, message_len) == "loaded" && phase.load() == kPhaseFirstLoad, "one first document");
    const Settings settings = readSettings(view("main").webview.Get());
    require(settings.dev_tools == FALSE, "a release build has no DevTools");
    require(settings.shortcuts == FALSE, "browser shortcuts turned off");
    require(settings.menus == TRUE, "the edit menu starts from WebView2's menu");
    require(settings.zoom == FALSE && settings.pinch == FALSE, "page zoom is off");
    require(settings.swipe == FALSE, "swipe navigation is off");
    require(settings.status_bar == FALSE, "no status bar");
    clickView("main", kPhaseEditMenus, {
        {"main", L"getSelection().removeAllRanges()", 400, 300, {}, {}, true},
        {"main", L"document.getElementById('i').focus()", 60, 25, {L"copy", L"paste", L"selectAll"}, {}, true},
        {"main", L"0", 30, 78, {L"copyLinkLocation"}, {}, true},
        {"main", L"0", 40, 130, {L"copyImage"}, {}, true},
        {"main", L"getSelection().selectAllChildren(document.getElementById('s'))", 40, 170, {L"copy"}, {}, true},
    });
}

void event(void *, const WindowsEvent *incoming) {
    if (incoming->kind == kStart) {
        KillTimer(fixture->windows.find(1)->second.hwnd, kFrameTimerId);
        const char html[] =
            "<!doctype html><title>Features Test</title><body style=\"margin:0;height:600px;font:16px sans-serif\">"
            "<input id=i style=\"position:absolute;left:20px;top:15px;width:200px\" value=\"hello world\">"
            "<a href=\"https://example.com/\" style=\"position:absolute;left:20px;top:70px\">a link</a>"
            "<img style=\"position:absolute;left:20px;top:110px;width:40px;height:40px\" src=\"data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==\">"
            "<p id=s style=\"position:absolute;left:20px;top:160px;margin:0\">select this sentence</p>"
            "<script>chrome.webview.postMessage('loaded')</script>";
        require(native_sdk_windows_load_window_webview(fixture, 1, html, sizeof(html) - 1, 0, nullptr, 0, nullptr, 0, nullptr, 0, 0) == 1, "load WebView");
    }
}

} // namespace

int main() {
    require(zoomShortcut(VK_OEM_PLUS, true, false) == 1 && zoomShortcut(VK_ADD, true, false) == 1, "Ctrl+Plus zooms in");
    require(zoomShortcut(VK_OEM_MINUS, true, false) == -1 && zoomShortcut(VK_SUBTRACT, true, false) == -1, "Ctrl+Minus zooms out");
    require(zoomShortcut('0', true, false) == 0 && zoomShortcut(VK_NUMPAD0, true, false) == 0, "Ctrl+0 resets");
    require(zoomShortcut(VK_OEM_PLUS, false, false) == kNoZoomShortcut && zoomShortcut(VK_OEM_PLUS, true, true) == kNoZoomShortcut && zoomShortcut('P', true, false) == kNoZoomShortcut, "other keys do not zoom");
    require(steppedZoomFactor(1.0, 1) == 1.1 && steppedZoomFactor(1.0, -1) == 0.9 && steppedZoomFactor(1.05, 1) == 1.1, "zoom steps over Chromium's levels");
    require(steppedZoomFactor(5.0, 1) == 5.0 && steppedZoomFactor(0.25, -1) == 0.25, "zoom stops at the ends");
    require(isDevToolsShortcut(VK_F12, false, false, false), "F12 opens DevTools");
    require(isDevToolsShortcut('I', true, true, false), "Ctrl+Shift+I opens DevTools");
    require(!isDevToolsShortcut('I', true, false, false) && !isDevToolsShortcut(VK_F12, true, false, false) && !isDevToolsShortcut(VK_F12, false, false, true), "other combinations do not");
    require(isBrowserContextMenuItem(L"reload", 33002, true) && isBrowserContextMenuItem(L"print", 35003, true) && isBrowserContextMenuItem(L"saveAs", 35004, true), "browser items");
    require(isBrowserContextMenuItem(L"other", kImportPasswordsCommandId, true), "Edge's Import passwords item, by its command id");
    require(!isBrowserContextMenuItem(L"copy", 50150, false) && !isBrowserContextMenuItem(L"paste", 50152, false) && !isBrowserContextMenuItem(L"other", 57328, false), "editing, writing direction and unknown items stay");
    require(isBrowserContextMenuItem(L"inspectElement", 50162, false) && !isBrowserContextMenuItem(L"inspectElement", 50162, true), "Inspect follows inspection");

    HANDLE finished = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    require(finished != nullptr, "watchdog event");
    std::thread watchdog([finished] {
        if (WaitForSingleObject(finished, 60000) != WAIT_OBJECT_0) {
            fprintf(stderr, "FAIL: stalled %s\n", kPhaseNames[phase.load()]);
            TerminateProcess(GetCurrentProcess(), 1);
        }
    });
    fixture = native_sdk_windows_create(
        "webview-features-test", 21, "WebView Features Test", 21,
        "dev.native-sdk.webview-features-test", sizeof("dev.native-sdk.webview-features-test") - 1,
        nullptr, 0, "main", 4, 0, 0, 640, 480,
        0, 0, 0, 1, 0, 0, 0, 2, 0);
    require(fixture != nullptr, "create host");
    native_sdk_windows_set_webview_features(fixture, 0, 0, kWebViewContextMenuEdit, 0, 0);
    const char origins[] = "zero://inline";
    native_sdk_windows_set_security_policy(fixture, origins, sizeof(origins) - 1, nullptr, 0, 0);
    native_sdk_windows_set_bridge_callback(fixture, bridge, nullptr);
    native_sdk_windows_run(fixture, event, nullptr);
    require(phase.load() == kPhaseDone, "the loop finished every phase");
    native_sdk_windows_destroy(fixture);
    SetEvent(finished);
    watchdog.join();
    CloseHandle(finished);
    puts("PASS: Windows WebView app settings");
    return 0;
}
