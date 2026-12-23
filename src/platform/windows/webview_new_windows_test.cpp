/* New-window requests in the Windows host, against a real (hidden)
 * WebView: target=_blank links, window.open, and a Ctrl, Shift or middle
 * click on an ordinary link. WebView2 must open no popup of its own:
 *
 *  - every request is marked handled before any other handler sees it (a
 *    second handler, added after the host's, checks), and window.open
 *    returns null to the page;
 *  - an external URL that external_links allows goes to the system browser
 *    once (the opener is replaced, g_open_external_url, so no browser
 *    starts);
 *  - the app's own pages, about:blank and external URLs the policy does
 *    not allow open nothing, and the host notes each on stderr (captured
 *    here into a file and checked line by line).
 *
 * Clicks go through DevTools Protocol input, as a user's would, so
 * Chromium's popup blocker lets window.open through. A watchdog names the
 * case that stalled. */
#include "webview2_host.cpp"

#include <io.h>

namespace {

template <> struct WebView2HandlerIid<ICoreWebView2ExecuteScriptCompletedHandler> {
    static const GUID &value() { return IID_ICoreWebView2ExecuteScriptCompletedHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler> {
    static const GUID &value() { return IID_ICoreWebView2CallDevToolsProtocolMethodCompletedHandler; }
};

struct Case {
    const char *name;
    /* Page script: go(href, target) sets the full-window link, or
     * window.action replaces the link's click with a function. */
    const wchar_t *script;
    const wchar_t *button;
    int buttons;
    int modifiers;
    /* The URL the request carries; empty also accepts about:blank. */
    const wchar_t *requested;
    /* What goes to the system browser, or nothing. */
    const wchar_t *opened;
    /* The page reports what window.open returned. */
    bool reports_open;
    /* The host's note on stderr, or none. */
    const char *note;
};

#define OWN_NOTE(origin) "native-sdk: blocked a new window for " origin ": WebViews open no windows of their own; open app windows through the window API\n"
#define POLICY_NOTE(origin) "native-sdk: blocked a new window for " origin ": security.navigation.external_links does not allow it\n"

const Case kCases[] = {
    {"a target=_blank link to the app's own page", L"go('https://own.example/page','_blank')", L"left", 1, 0,
        L"https://own.example/page", L"", false, OWN_NOTE("https://own.example")},
    {"a target=_blank link the policy allows", L"go('https://allowed.example/docs','_blank')", L"left", 1, 0,
        L"https://allowed.example/docs", L"https://allowed.example/docs", false, ""},
    {"a target=_blank link the policy does not allow", L"go('https://other.example/','_blank')", L"left", 1, 0,
        L"https://other.example/", L"", false, POLICY_NOTE("https://other.example")},
    {"window.open of an allowed URL", L"window.action=function(){report(window.open('https://allowed.example/opened'))}", L"left", 1, 0,
        L"https://allowed.example/opened", L"https://allowed.example/opened", true, ""},
    {"window.open with no URL", L"window.action=function(){report(window.open())}", L"left", 1, 0,
        L"", L"", true, OWN_NOTE("about:blank")},
    {"a Ctrl click on an allowed link", L"go('https://allowed.example/ctrl','')", L"left", 1, 2,
        L"https://allowed.example/ctrl", L"https://allowed.example/ctrl", false, ""},
    {"a Shift click on an allowed link", L"go('https://allowed.example/shift','')", L"left", 1, 8,
        L"https://allowed.example/shift", L"https://allowed.example/shift", false, ""},
    {"a middle click on a link the policy does not allow", L"go('https://other.example/middle','')", L"middle", 4, 0,
        L"https://other.example/middle", L"", false, POLICY_NOTE("https://other.example")},
};
constexpr size_t kCaseCount = sizeof(kCases) / sizeof(kCases[0]);

std::atomic<size_t> current{0};
std::atomic<bool> loaded{false};
Host *fixture = nullptr;
std::vector<std::wstring> opened;
int requests = 0;
bool open_reported = false;
int settle_polls = 0;
/* Failures go to the console; stderr itself goes to notes_path, where the
 * host's notes are checked against every case's so far. */
FILE *console = stderr;
std::wstring notes_path;
std::string notes_expected;

void require(bool condition, const char *message) {
    if (condition) return;
    const size_t index = current.load();
    fprintf(console, "FAIL (%s): %s\n", !loaded.load() ? "waiting for the first document" : index < kCaseCount ? kCases[index].name : "done", message);
    ExitProcess(1);
}

ChildWebView &mainView() {
    auto found = fixture->webviews.find(webViewKey(1, "main"));
    require(found != fixture->webviews.end(), "main view exists");
    return found->second;
}

void recordOpen(const std::wstring &url) {
    opened.push_back(url);
}

std::string readNotes() {
    fflush(stderr);
    FILE *file = _wfopen(notes_path.c_str(), L"rb");
    if (!file) return std::string("<missing>");
    std::string bytes;
    char buffer[256];
    size_t count = 0;
    while ((count = fread(buffer, 1, sizeof(buffer), file)) > 0) bytes.append(buffer, count);
    fclose(file);
    return bytes;
}

/* Run the case's script, then click the full-window link through DevTools
 * Protocol input with the case's button and modifiers. */
void startCase(size_t index) {
    current.store(index);
    requests = 0;
    open_reported = false;
    settle_polls = 0;
    opened.clear();
    const Case &test = kCases[index];
    ICoreWebView2 *webview = mainView().webview.Get();
    require(SUCCEEDED(webview->ExecuteScript(test.script, Callback<ICoreWebView2ExecuteScriptCompletedHandler>(
        [webview, test](HRESULT, LPCWSTR) -> HRESULT {
            for (const wchar_t *type : {L"mousePressed", L"mouseReleased"}) {
                wchar_t params[200];
                swprintf(params, 200, L"{\"type\":\"%ls\",\"x\":50,\"y\":50,\"button\":\"%ls\",\"buttons\":%d,\"clickCount\":1,\"modifiers\":%d}",
                    type, test.button, test.buttons, test.modifiers);
                webview->CallDevToolsProtocolMethod(L"Input.dispatchMouseEvent", params,
                    Callback<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler>([](HRESULT, LPCWSTR) -> HRESULT { return S_OK; }).Get());
            }
            return S_OK;
        }).Get())), "run the case's script");
}

/* After the request: wait for the queued system-browser open and the
 * page's report, then check nothing else happened. */
VOID CALLBACK settle(HWND, UINT, UINT_PTR timer, DWORD) {
    KillTimer(nullptr, timer);
    const Case &test = kCases[current.load()];
    const bool wants_open = test.opened[0] != L'\0';
    settle_polls += 1;
    const bool waiting = (wants_open && opened.empty()) || (test.reports_open && !open_reported);
    if (waiting && settle_polls < 40) {
        require(SetTimer(nullptr, 0, 50, settle) != 0, "settle timer");
        return;
    }
    if (settle_polls < 6) {
        /* Give a wrong extra open time to show. */
        require(SetTimer(nullptr, 0, 50, settle) != 0, "settle timer");
        return;
    }
    require(requests == 1, "one new-window request");
    if (wants_open) {
        if (opened.size() != 1 || opened[0] != test.opened)
            fprintf(console, "opened %zu: %s\n", opened.size(), opened.empty() ? "" : narrow(opened[0]).c_str());
        require(opened.size() == 1 && opened[0] == test.opened, "the URL goes to the system browser once");
    } else {
        require(opened.empty(), "nothing goes to the system browser");
    }
    if (test.reports_open) require(open_reported, "the page heard window.open's answer");
    notes_expected += test.note;
    const std::string notes = readNotes();
    if (notes != notes_expected) fprintf(console, "notes:\n%sexpected:\n%s", notes.c_str(), notes_expected.c_str());
    require(notes == notes_expected, "the host's note on stderr");
    const size_t next = current.load() + 1;
    if (next == kCaseCount) {
        current.store(next);
        native_sdk_windows_stop(fixture);
        return;
    }
    startCase(next);
}

void bridge(void *, uint64_t window_id, const char *label, size_t label_len, const char *message_bytes, size_t message_len, const char *, size_t) {
    require(window_id == 1 && std::string(label, label_len) == "main", "view identity");
    const std::string message(message_bytes, message_len);
    if (message == "loaded") {
        require(!loaded.exchange(true), "one first document");
        /* Added after the host's own handler, so it sees the host's answer. */
        EventRegistrationToken token = {};
        require(SUCCEEDED(mainView().webview->add_NewWindowRequested(Callback<ICoreWebView2NewWindowRequestedEventHandler>(
            [](ICoreWebView2 *, ICoreWebView2NewWindowRequestedEventArgs *args) -> HRESULT {
                const Case &test = kCases[current.load()];
                BOOL handled = FALSE;
                args->get_Handled(&handled);
                require(handled == TRUE, "the host handled the request: WebView2 opens no popup");
                LPWSTR uri_bytes = nullptr;
                args->get_Uri(&uri_bytes);
                const std::wstring uri = uri_bytes ? uri_bytes : L"";
                if (uri_bytes) CoTaskMemFree(uri_bytes);
                const bool blank_ok = test.requested[0] == L'\0' && (uri.empty() || uri == L"about:blank");
                if (!blank_ok && uri != test.requested) fprintf(console, "requested: %s\n", narrow(uri).c_str());
                require(blank_ok || uri == test.requested, "the request carries the link's URL");
                requests += 1;
                if (requests == 1) require(SetTimer(nullptr, 0, 50, settle) != 0, "settle timer");
                return S_OK;
            }).Get(), &token)), "observe new-window requests");
        startCase(0);
        return;
    }
    if (message.rfind("open:", 0) == 0) {
        require(kCases[current.load()].reports_open, "a window.open answer belongs to a window.open case");
        if (message != "open:null") fprintf(console, "window.open: %s\n", message.c_str());
        require(message == "open:null", "window.open returns null");
        open_reported = true;
        return;
    }
    fprintf(console, "message: %s\n", message.c_str());
    require(false, "an expected page message");
}

void event(void *, const WindowsEvent *incoming) {
    if (incoming->kind != kStart) return;
    KillTimer(fixture->windows.find(1)->second.hwnd, kFrameTimerId);
    const char html[] =
        "<!doctype html><title>New Windows Test</title><body style=\"margin:0\">"
        "<a id=\"l\" href=\"#\" style=\"position:fixed;left:0;top:0;width:100%;height:100%;display:block\">link</a><script>"
        "var l=document.getElementById('l');"
        "l.addEventListener('click',function(e){var f=window.action;if(f){e.preventDefault();window.action=null;f();}});"
        "function go(href,target){window.action=null;l.href=href;l.target=target;}"
        "function report(w){chrome.webview.postMessage('open:'+(w===null?'null':'window'))}"
        "chrome.webview.postMessage('loaded')"
        "</script>";
    require(native_sdk_windows_load_window_webview(fixture, 1, html, sizeof(html) - 1, 0, nullptr, 0, nullptr, 0, nullptr, 0, 0) == 1, "load WebView");
}

} // namespace

int main() {
    g_open_external_url = recordOpen;
    wchar_t temp[MAX_PATH] = {};
    require(GetTempPathW(MAX_PATH, temp) > 0, "temp path");
    notes_path = std::wstring(temp) + L"native-sdk-new-windows-notes-" + std::to_wstring(GetCurrentProcessId()) + L".txt";
    fflush(stderr);
    console = _fdopen(_dup(_fileno(stderr)), "w");
    require(console != nullptr, "keep the console");
    setvbuf(console, nullptr, _IONBF, 0);
    require(_wfreopen(notes_path.c_str(), L"wb", stderr) != nullptr, "capture stderr");
    HANDLE finished = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    require(finished != nullptr, "watchdog event");
    std::thread watchdog([finished] {
        if (WaitForSingleObject(finished, 60000) != WAIT_OBJECT_0) {
            const size_t index = current.load();
            fprintf(console, "FAIL: stalled on %s\n", !loaded.load() ? "the first document" : index < kCaseCount ? kCases[index].name : "shutdown");
            TerminateProcess(GetCurrentProcess(), 1);
        }
    });
    fixture = native_sdk_windows_create(
        "webview-new-windows-test", 24, "WebView New Windows Test", 24,
        "dev.native-sdk.webview-new-windows-test", sizeof("dev.native-sdk.webview-new-windows-test") - 1,
        nullptr, 0, "main", 4, 0, 0, 640, 480,
        0, 0, 0, 1, 0, 0, 0, 2, 0);
    require(fixture != nullptr, "create host");
    const char origins[] = "zero://inline\nhttps://own.example";
    const char external[] = "https://allowed.example/*";
    native_sdk_windows_set_security_policy(fixture, origins, sizeof(origins) - 1, external, sizeof(external) - 1, 1);
    const char *wildcard[] = { "*" };
    const native_sdk_webview_policy_t policy = { "browser", wildcard, 1, {} };
    native_sdk_windows_set_webview_security(fixture, &policy, 1);
    // The main view sends this link to the browser below. A listed child
    // owns it, so a popup request just writes a note and opens nothing.
    ChildWebView child;
    child.label = "browser";
    refuseNewWindow(fixture, &child, L"https://allowed.example/docs");
    notes_expected = OWN_NOTE("https://allowed.example");
    require(readNotes() == notes_expected && opened.empty(), "child popup is refused locally");
    native_sdk_windows_set_bridge_callback(fixture, bridge, nullptr);
    native_sdk_windows_run(fixture, event, nullptr);
    require(current.load() == kCaseCount, "the loop finished every case");
    native_sdk_windows_destroy(fixture);
    _wfreopen(L"NUL", L"w", stderr);
    DeleteFileW(notes_path.c_str());
    SetEvent(finished);
    watchdog.join();
    CloseHandle(finished);
    puts("PASS: Windows WebView new-window requests");
    return 0;
}
