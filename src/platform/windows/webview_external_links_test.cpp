/* External links in the Windows host: which URLs a page may hand to the
 * system through security.navigation.external_links.
 *
 * First the host's own list, set through native_sdk_windows_set_security_policy
 * and matched as the navigation and new-window handlers match it:
 *
 *  - "*" allows http and https URLs, and no custom scheme, mailto:, file:,
 *    javascript:, data: or blob: URL;
 *  - "mailto:*" and exact entries open the schemes they name;
 *  - an exact http(s) entry still allows the other URLs of its origin, an
 *    exact entry of another scheme only itself;
 *  - a link for another app (mailto:, tel:) is "<scheme>://local", never
 *    the app's own zero://inline, so the default allowed_origins do not
 *    keep it from external_links; data:, blob: and about: stay inline.
 *
 * Then a real (hidden) WebView with external_links ["*", "mailto:*"]: a
 * click that navigates the page or calls window.open with a custom scheme
 * opens nothing, while an http(s) URL and the mailto: URL the policy names
 * go to the system once (the opener is replaced, g_open_external_url, so
 * nothing starts). The host cancels each navigation, and its new-window
 * notes on stderr are captured into a file and checked line by line.
 * Clicks go through DevTools Protocol input, as a user's would. A watchdog
 * names the case that stalled. */
#include "webview2_host.cpp"

#include <io.h>

namespace {

template <> struct WebView2HandlerIid<ICoreWebView2ExecuteScriptCompletedHandler> {
    static const GUID &value() { return IID_ICoreWebView2ExecuteScriptCompletedHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler> {
    static const GUID &value() { return IID_ICoreWebView2CallDevToolsProtocolMethodCompletedHandler; }
};

FILE *console = stderr;

void require(bool condition, const char *message);

struct ListCase {
    const char *url;
    bool allowed;
};

/* external_links ["*", "mailto:*", "zoommtg://zoom.us"]. */
const ListCase kWildcardList[] = {
    {"http://example.com/", true},
    {"https://example.com/docs?q=1", true},
    {"zoommtg://zoom.us/join?confno=1", false},
    {"zoommtg://zoom.us", true},
    {"smb://server/share", false},
    {"ms-settings:privacy", false},
    {"mailto:someone@example.com", true},
    {"tel:+15550100", false},
    {"file:///C:/Windows/System32/calc.exe", false},
    {"javascript:alert(1)", false},
    {"data:text/html,<p>x</p>", false},
    {"blob:https://own.example/0b7c6e4e", false},
    {"C:/Windows/notepad.exe", false},
    {"about:blank", false},
    {"zero://app/index.html", false},
};

/* external_links ["https://exact.example", "zoommtg://zoom.us"]. */
const ListCase kExactList[] = {
    {"https://exact.example", true},
    {"https://exact.example/page", true},
    {"https://other.example/", false},
    {"zoommtg://zoom.us", true},
    {"zoommtg://zoom.us/join", false},
};

void setExternal(Host *host, const char *external) {
    const char origins[] = "zero://inline\nhttps://own.example";
    native_sdk_windows_set_security_policy(host, origins, sizeof(origins) - 1, external, strlen(external), 1);
}

template <size_t N>
void checkList(Host *host, const char *external, const ListCase (&cases)[N]) {
    setExternal(host, external);
    for (const ListCase &test : cases) {
        const bool allowed = externalListMatches(host->allowed_external_urls, test.url);
        if (allowed != test.allowed) fprintf(console, "external_links %s: %s\n", external, test.url);
        require(allowed == test.allowed, test.allowed ? "the list allows the URL" : "the list does not allow the URL");
    }
}

struct OriginCase {
    const char *url;
    const char *origin;
};

const OriginCase kOrigins[] = {
    {"mailto:someone@example.com", "mailto://local"},
    {"MAILTO:someone@example.com", "mailto://local"},
    {"tel:+15550100", "tel://local"},
    {"ms-settings:privacy", "ms-settings://local"},
    {"data:text/plain,x", "zero://inline"},
    {"blob:null/0b7c6e4e", "zero://inline"},
    {"about:blank", "zero://inline"},
    {"ABOUT:blank", "zero://inline"},
    {"", "zero://inline"},
    {"https://own.example/page", "https://own.example"},
};

void checkOrigins(Host *host) {
    setExternal(host, "");
    for (const OriginCase &test : kOrigins) {
        const std::string origin = originForUrl(test.url);
        if (origin != test.origin) fprintf(console, "origin of %s: %s\n", test.url, origin.c_str());
        require(origin == test.origin, "the URL's origin");
    }
    require(!policyListMatches(host->allowed_origins, "mailto:someone@example.com"), "the app's own origins do not cover a mailto: link");
    require(policyListMatches(host->allowed_origins, "data:text/plain,x"), "data: stays inline content");
}

struct Case {
    const char *name;
    /* Runs inside the click, so the page acts on a user gesture. */
    const wchar_t *action;
    bool new_window;
    /* The URL the navigation or new-window request carries. */
    const wchar_t *requested;
    /* What goes to the system, or nothing. */
    const wchar_t *opened;
    /* The host's note on stderr, or none. */
    const char *note;
    bool child = false;
    bool allow_in_view = false;
    bool deny_mail = false;
};

#define POLICY_NOTE(origin) "native-sdk: blocked a new window for " origin ": security.navigation.external_links does not allow it\n"

const Case kCases[] = {
    {"a page navigation to a custom scheme", L"location.href='zoommtg://zoom.us/join?confno=1'", false,
        L"zoommtg://zoom.us/join?confno=1", L"", ""},
    {"a page navigation to an http(s) URL", L"location.href='https://other.example/docs'", false,
        L"https://other.example/docs", L"https://other.example/docs", ""},
    {"a page navigation to the mailto: URL the policy names", L"location.href='mailto:someone@example.com'", false,
        L"mailto:someone@example.com", L"mailto:someone@example.com", ""},
    {"window.open of a custom scheme", L"report(window.open('smb://server/share'))", true,
        L"smb://server/share", L"", POLICY_NOTE("smb://server")},
    {"window.open of the mailto: URL the policy names", L"report(window.open('mailto:someone@example.com'))", true,
        L"mailto:someone@example.com", L"mailto:someone@example.com", ""},
    {"window.open of an http(s) URL", L"report(window.open('https://other.example/opened'))", true,
        L"https://other.example/opened", L"https://other.example/opened", ""},
    {"a listed child follows a web link in place", L"location.href='https://other.example/docs'", false,
        L"https://other.example/docs", L"", "", true, true},
    {"a listed child sends mail to the system", L"location.href='mailto:someone@example.com'", false,
        L"mailto:someone@example.com", L"mailto:someone@example.com", "", true},
    {"a listed child cannot send mail without an external grant", L"location.href='mailto:someone@example.com'", false,
        L"mailto:someone@example.com", L"", "", true, false, true},
};
constexpr size_t kCaseCount = sizeof(kCases) / sizeof(kCases[0]);

std::atomic<size_t> current{0};
std::atomic<bool> loaded{false};
Host *fixture = nullptr;
std::vector<std::wstring> opened;
int requests = 0;
bool open_reported = false;
int settle_polls = 0;
std::wstring notes_path;
std::string notes_expected;

void require(bool condition, const char *message) {
    if (condition) return;
    const size_t index = current.load();
    fprintf(console, "FAIL (%s): %s\n", !loaded.load() ? "before the first document" : index < kCaseCount ? kCases[index].name : "done", message);
    ExitProcess(1);
}

ChildWebView &activeView() {
    auto found = fixture->webviews.find(webViewKey(1, kCases[current.load()].child ? "browser" : "main"));
    require(found != fixture->webviews.end(), "active view exists");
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

/* Set the case's action, then click the full-window link through DevTools
 * Protocol input. */
void startCase(size_t index) {
    current.store(index);
    requests = 0;
    open_reported = false;
    settle_polls = 0;
    opened.clear();
    const Case &test = kCases[index];
    if (test.deny_mail) setExternal(fixture, "*");
    ICoreWebView2 *webview = activeView().webview.Get();
    const std::wstring script = std::wstring(L"window.action=function(){") + test.action + L"}";
    require(SUCCEEDED(webview->ExecuteScript(script.c_str(), Callback<ICoreWebView2ExecuteScriptCompletedHandler>(
        [webview](HRESULT, LPCWSTR) -> HRESULT {
            for (const wchar_t *type : {L"mousePressed", L"mouseReleased"}) {
                wchar_t params[200];
                swprintf(params, 200, L"{\"type\":\"%ls\",\"x\":50,\"y\":50,\"button\":\"left\",\"buttons\":1,\"clickCount\":1,\"modifiers\":0}", type);
                webview->CallDevToolsProtocolMethod(L"Input.dispatchMouseEvent", params,
                    Callback<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler>([](HRESULT, LPCWSTR) -> HRESULT { return S_OK; }).Get());
            }
            return S_OK;
        }).Get())), "run the case's script");
}

void loadPage(bool child);

/* After the request: wait for the queued open and the page's report, then
 * check nothing else happened. */
VOID CALLBACK settle(HWND, UINT, UINT_PTR timer, DWORD) {
    KillTimer(nullptr, timer);
    const Case &test = kCases[current.load()];
    const bool wants_open = test.opened[0] != L'\0';
    settle_polls += 1;
    const bool waiting = (wants_open && opened.empty()) || (test.new_window && !open_reported);
    if (waiting && settle_polls < 40) {
        require(SetTimer(nullptr, 0, 50, settle) != 0, "settle timer");
        return;
    }
    if (settle_polls < 6) {
        /* Give a wrong extra open time to show. */
        require(SetTimer(nullptr, 0, 50, settle) != 0, "settle timer");
        return;
    }
    require(requests == 1, "one request reached the host");
    if (wants_open) {
        if (opened.size() != 1 || opened[0] != test.opened)
            fprintf(console, "opened %zu: %s\n", opened.size(), opened.empty() ? "" : narrow(opened[0]).c_str());
        require(opened.size() == 1 && opened[0] == test.opened, "the URL goes to the system once");
    } else {
        if (!opened.empty()) fprintf(console, "opened: %s\n", narrow(opened[0]).c_str());
        require(opened.empty(), "nothing goes to the system");
    }
    if (test.new_window) require(open_reported, "the page heard window.open's answer");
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
    if (kCases[next].child && !test.child) {
        current.store(next);
        loadPage(true);
        return;
    }
    startCase(next);
}

/* One request per case, with the case's URL; the first starts settling. */
void noteRequest(const std::wstring &uri) {
    const Case &test = kCases[current.load()];
    if (uri != test.requested) fprintf(console, "requested: %s\n", narrow(uri).c_str());
    require(uri == test.requested, "the request carries the case's URL");
    requests += 1;
    if (requests == 1) require(SetTimer(nullptr, 0, 50, settle) != 0, "settle timer");
}

void bridge(void *, uint64_t window_id, const char *label, size_t label_len, const char *message_bytes, size_t message_len, const char *, size_t) {
    if (current.load() >= kCaseCount) return;
    const bool child = kCases[current.load()].child;
    require(window_id == 1 && std::string(label, label_len) == (child ? "browser" : "main"), "view identity");
    const std::string message(message_bytes, message_len);
    if (message == "loaded") {
        require(loaded.exchange(true) == child, "main document followed by child document");
        /* Added after the host's own handlers, so they see its answers. */
        EventRegistrationToken token = {};
        require(SUCCEEDED(activeView().webview->add_NavigationStarting(Callback<ICoreWebView2NavigationStartingEventHandler>(
            [](ICoreWebView2 *, ICoreWebView2NavigationStartingEventArgs *args) -> HRESULT {
                if (current.load() >= kCaseCount || kCases[current.load()].new_window) return S_OK;
                BOOL cancel = FALSE;
                args->get_Cancel(&cancel);
                const bool allowed = kCases[current.load()].allow_in_view;
                require(cancel == (allowed ? FALSE : TRUE), "the host applies this view's navigation policy");
                // Observe the real host decision, then keep the fixture offline.
                if (allowed) args->put_Cancel(TRUE);
                LPWSTR uri_bytes = nullptr;
                args->get_Uri(&uri_bytes);
                const std::wstring uri = uri_bytes ? uri_bytes : L"";
                if (uri_bytes) CoTaskMemFree(uri_bytes);
                noteRequest(uri);
                return S_OK;
            }).Get(), &token)), "observe navigations");
        require(SUCCEEDED(activeView().webview->add_NewWindowRequested(Callback<ICoreWebView2NewWindowRequestedEventHandler>(
            [](ICoreWebView2 *, ICoreWebView2NewWindowRequestedEventArgs *args) -> HRESULT {
                if (current.load() >= kCaseCount) return S_OK;
                require(kCases[current.load()].new_window, "a new-window request belongs to a window.open case");
                BOOL handled = FALSE;
                args->get_Handled(&handled);
                require(handled == TRUE, "the host handled the request: WebView2 opens no popup");
                LPWSTR uri_bytes = nullptr;
                args->get_Uri(&uri_bytes);
                const std::wstring uri = uri_bytes ? uri_bytes : L"";
                if (uri_bytes) CoTaskMemFree(uri_bytes);
                noteRequest(uri);
                return S_OK;
            }).Get(), &token)), "observe new-window requests");
        startCase(current.load());
        return;
    }
    if (message.rfind("open:", 0) == 0) {
        require(kCases[current.load()].new_window, "a window.open answer belongs to a window.open case");
        if (message != "open:null") fprintf(console, "window.open: %s\n", message.c_str());
        require(message == "open:null", "window.open returns null");
        open_reported = true;
        return;
    }
    fprintf(console, "message: %s\n", message.c_str());
    require(false, "an expected page message");
}

void loadPage(bool child) {
    const char html[] =
        "<!doctype html><title>External Links Test</title><body style=\"margin:0\">"
        "<a id=\"l\" href=\"#\" style=\"position:fixed;left:0;top:0;width:100%;height:100%;display:block\">link</a><script>"
        "document.getElementById('l').addEventListener('click',function(e){e.preventDefault();var f=window.action;window.action=null;if(f)f();});"
        "function report(w){chrome.webview.postMessage('open:'+(w===null?'null':'window'))}"
        "chrome.webview.postMessage('loaded')"
        "</script>";
    if (child) {
        require(native_sdk_windows_create_webview(fixture, 1, "browser", 7, "about:blank", 11, 0, 0, 300, 200, 1, 0, 1) == 1, "create child");
        // Its controller is created asynchronously. Give it the same
        // inline fixture as main before its first load.
        activeView().source_kind = 0;
        activeView().source = html;
        return;
    }
    require(native_sdk_windows_load_window_webview(fixture, 1, html, sizeof(html) - 1, 0, nullptr, 0, nullptr, 0, nullptr, 0, 0) == 1, "load WebView");
}

void event(void *, const WindowsEvent *incoming) {
    if (incoming->kind != kStart) return;
    KillTimer(fixture->windows.find(1)->second.hwnd, kFrameTimerId);
    loadPage(false);
}

} // namespace

int main() {
    g_open_external_url = recordOpen;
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
        "webview-external-links-test", 27, "WebView External Links Test", 27,
        "dev.native-sdk.webview-external-links-test", sizeof("dev.native-sdk.webview-external-links-test") - 1,
        nullptr, 0, "main", 4, 0, 0, 640, 480,
        0, 0, 0, 1, 0, 0, 0, 2, 0);
    require(fixture != nullptr, "create host");

    checkList(fixture, "*\nmailto:*\nzoommtg://zoom.us", kWildcardList);
    checkList(fixture, "https://exact.example\nzoommtg://zoom.us", kExactList);
    const char *wildcard[] = { "*" };
    const native_sdk_webview_policy_t policy = { "browser", wildcard, 1, {} };
    native_sdk_windows_set_webview_security(fixture, &policy, 1);
    ChildWebView child;
    child.label = "browser";
    require(webViewAllowsNavigation(fixture, child, "https://first.example") &&
            webViewAllowsNavigation(fixture, child, "https://second.example"), "cross-site child navigation");
    require(!webViewAllowsNavigation(fixture, child, "zero://app") &&
            !webViewAllowsNavigation(fixture, child, kAssetVirtualOrigin), "web wildcard excludes bundled documents");
    checkOrigins(fixture);

    wchar_t temp[MAX_PATH] = {};
    require(GetTempPathW(MAX_PATH, temp) > 0, "temp path");
    notes_path = std::wstring(temp) + L"native-sdk-external-links-notes-" + std::to_wstring(GetCurrentProcessId()) + L".txt";
    fflush(stderr);
    console = _fdopen(_dup(_fileno(stderr)), "w");
    require(console != nullptr, "keep the console");
    setvbuf(console, nullptr, _IONBF, 0);
    require(_wfreopen(notes_path.c_str(), L"wb", stderr) != nullptr, "capture stderr");

    setExternal(fixture, "*\nmailto:*");
    native_sdk_windows_set_bridge_callback(fixture, bridge, nullptr);
    native_sdk_windows_run(fixture, event, nullptr);
    require(current.load() == kCaseCount, "the loop finished every case");
    native_sdk_windows_destroy(fixture);
    _wfreopen(L"NUL", L"w", stderr);
    DeleteFileW(notes_path.c_str());
    SetEvent(finished);
    watchdog.join();
    CloseHandle(finished);
    puts("PASS: Windows WebView external links");
    return 0;
}
