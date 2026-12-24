/* Run a fresh A -> B history and a failed first load (--retry) in separate
 * WebViews. Drive links with CDP mouse input so IsUserInitiated distinguishes
 * the timer. */
#define NOMINMAX
#include <winsock2.h>
#include <optional>
#include "webview2_host.cpp"

namespace {
template <> struct WebView2HandlerIid<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler> {
    static const GUID &value() { return IID_ICoreWebView2CallDevToolsProtocolMethodCompletedHandler; }
};

Host *fixture;
std::string origin, retry_origin;
SOCKET retry_listener;
std::thread recovery;
bool loading, saw_start, downloaded, blocked, stopped;
int error_reason, navigation_events, completions;
std::string title, failed_url;
bool retry;
HANDLE drop_request;
std::atomic<bool> online{false}, attempted{false};
// Publish snapshots for the watchdog without reading WebView2 objects
// from a different thread.
std::atomic<bool> main_ready{false}, child_ready{false}, first_failed{false};
std::atomic<UINT64> pending{0};
std::atomic<int> step{0};
int navigations = 0, popups = 0, b_reloads = 0;
bool retry_reload_seen = false;
int main_navigations = 0, main_popups = 0;
bool timer_ran = false, saved = false, restored = false, main_clicked = false;
std::string current;
bool back, forward;
struct {
    bool available, cancelled, completed, succeeded;
    UINT64 id;
    std::string target;
} retry_back;

void require(bool ok, const char *message) {
    if (ok) return;
    const int current_step = step.load();
    fprintf(stderr, "FAIL (%s) at step %d: %s\n", retry ? "retry" : "direct", current_step, message);
    if (!current_step) {
        fprintf(stderr, "main_ready=%d child_ready=%d attempted=%d pending_navigation=%llu first_failed=%d\n",
            main_ready.load(), child_ready.load(), attempted.load(),
            static_cast<unsigned long long>(pending.load()), first_failed.load());
    }
    fflush(stderr);
    ExitProcess(1);
}

void serve(SOCKET listener) {
    const std::string body = R"HTML(<!doctype html>
<title>Page</title>
<style>a,button{position:absolute;left:0;width:200px;height:40px}</style>
<a href="/b" style="top:0">next</a>
<a href="/link" target="_blank" style="top:40px">popup</a>
<button onclick="window.open('/button')" style="top:80px">open</button>
<input id="text" style="position:absolute;top:130px">
<a href="/download" style="top:160px">download</a>
<script>
function send(s){chrome.webview.postMessage(s)}
if(!window.zero) send('child bridge missing')
for(const name of ['webview:navigate','webview:new-window']) zero.on(name,()=>send('leaked'))
if(performance.getEntriesByType('navigation')[0].type==='reload') send('reload:'+location.pathname)
if(location.pathname==='/a') setTimeout(()=>{window.open('/auto');send('timer')},50)
</script>)HTML";
    const auto page = [](const char *status, const std::string &html) {
        return std::string("HTTP/1.1 ") + status + "\r\nContent-Type: text/html\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: " +
            std::to_string(html.size()) + "\r\n\r\n" + html;
    };
    const std::string response = page("200 OK", body);
    // A site's own error page whose image never arrives. Its address and
    // history count as soon as the view switches to it.
    const std::string unfinished = page("404 Not Found", body + "<img src='/hang'>");
    const std::string empty = page("200 OK", "<!doctype html><p>Untitled</p>");
    const std::string no_content = "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n";
    const std::string attachment = "HTTP/1.1 200 OK\r\nContent-Disposition: attachment; filename=test.txt\r\n"
        "Content-Type: application/octet-stream\r\nContent-Length: 3\r\nConnection: close\r\n\r\nabc";
    const std::string missing = page("404 Not Found", "<title>Missing</title>Site error");
    std::vector<SOCKET> hanging;
    for (;;) {
        SOCKET client = accept(listener, nullptr, nullptr);
        if (client == INVALID_SOCKET) {
            for (SOCKET held : hanging) closesocket(held);
            return;
        }
        DWORD timeout = 1000;
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, reinterpret_cast<const char *>(&timeout), sizeof(timeout));
        char request[4096];
        int received = 0;
        while (received < static_cast<int>(sizeof(request)) && !memchr(request, 10, received)) {
            int count = recv(client, request + received, sizeof(request) - received, 0);
            if (count <= 0) break;
            received += count;
        }
        if (received > 0) {
            const bool hang = received >= 9 && memcmp(request, "GET /hang", 9) == 0;
            if (hang) {
                hanging.push_back(client);
                continue;
            }
            const std::string line(request, received);
            const auto &reply = line.find("GET /b ") == 0 ? unfinished :
                line.find("GET /download ") == 0 ? attachment :
                line.find("GET /204 ") == 0 ? no_content :
                line.find("GET /empty ") == 0 ? empty :
                line.find("GET /missing ") == 0 ? missing : response;
            if (online) send(client, reply.data(), static_cast<int>(reply.size()), 0);
            else if (received >= 7 && memcmp(request, "GET /a ", 7) == 0) {
                // Hold the first request until its failure observer is installed.
                attempted = true;
                require(WaitForSingleObject(drop_request, 30000) == WAIT_OBJECT_0, "waiting to drop the offline request");
            }
        }
        closesocket(client);
    }
}

void click(ChildWebView &view, int y) {
    for (int down : {1, 0}) {
        wchar_t params[180];
        swprintf(params, 180, L"{\"type\":\"%ls\",\"x\":50,\"y\":%d,\"button\":\"left\",\"buttons\":%d,\"clickCount\":1}",
            down ? L"mousePressed" : L"mouseReleased", y, down);
        require(SUCCEEDED(view.webview->CallDevToolsProtocolMethod(L"Input.dispatchMouseEvent", params,
            Callback<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler>(
                [](HRESULT hr, LPCWSTR) -> HRESULT { require(SUCCEEDED(hr), "dispatch input"); return S_OK; }).Get())), "send click");
    }
}

void action(int value) {
    require(native_sdk_windows_webview_action(fixture, 1, "browser", 7, value), "history command");
}

void visible(bool value) {
    require(native_sdk_windows_set_view_visible(fixture, 1, "browser", 7, value), "change visibility");
    auto &child = fixture->webviews.at(webViewKey(1, "browser"));
    BOOL shown = FALSE;
    require(SUCCEEDED(child.controller->get_IsVisible(&shown)) && !!shown == value, "controller visibility");
    require(!!(GetWindowLongPtrW(child.hwnd, GWL_STYLE) & WS_VISIBLE) == value, "hit testing follows visibility");
}

void bridge(void *, uint64_t window_id, const char *label, size_t label_len, const char *bytes, size_t length,
            const char *source, size_t source_len) {
    const std::string view(label, label_len), sender(source, source_len), message(bytes, length);
    const bool from_main = window_id == 1 && view == "main" && sender == "zero://inline";
    const bool from_child = window_id == 1 && view == "browser" && sender == origin;
    if (from_main && message == "ready") {
        require(!main_ready, "main page ready once");
        const auto url = origin + "/a";
        require(native_sdk_windows_create_webview(fixture, 1, "browser", 7, url.c_str(), url.size(), 0, 0, 320, 220, 1, 0, 1), "child");
        main_ready = true;
    } else if (from_main && message == "webview:navigate") ++main_navigations;
    else if (from_main && message == "webview:new-window") ++main_popups;
    else if (from_main && message == "main") main_clicked = true;
    else if (window_id == 1 && view == "browser" && sender == retry_origin && message == "reload:/retry") return;
    else if (from_child && message == "reload:/a") {
        // WebView2 can classify Navigate to the same failed URL as a reload.
        require(retry && step == 1 && first_failed && online && !retry_reload_seen, "unexpected /a retry report");
        retry_reload_seen = true;
    } else if (from_child && message == "reload:/b") {
        require(!retry && step == 3 && !b_reloads, "unexpected /b reload report");
        ++b_reloads;
    } else if (from_child && message == "timer") timer_ran = true;
    else if (from_child && message == "saved") saved = true;
    else if (from_child && message == "restored") restored = true;
    else {
        fprintf(stderr, "Unexpected message from window %llu %s (%s): %s\n",
            static_cast<unsigned long long>(window_id), view.c_str(), sender.c_str(), message.c_str());
        require(false, "unexpected bridge message");
    }
}

void expectPage(const char *path, bool can_back, bool can_forward, int count) {
    if (current != origin + path || back != can_back || forward != can_forward || navigations != count)
        fprintf(stderr, "Got %s back=%d forward=%d count=%d\n", current.c_str(), back, forward, navigations);
    require(current == origin + path && back == can_back && forward == can_forward, "committed URL and history flags");
    require(navigations == count, "one event per state change");
}

// Sample WebView2 independently of the SDK event, and wait for the CDP
// entries before issuing another command that could change the history.
struct EnginePage {
    std::string url;
    bool back, forward;
};

std::optional<EnginePage> history(ChildWebView &child, const char *stage) {
    static int requested = -1, recorded = -1;
    const int index = step.load();
    if (requested != index) {
        requested = index;
        require(SUCCEEDED(child.webview->CallDevToolsProtocolMethod(L"Page.getNavigationHistory", L"{}",
            Callback<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler>(
                [stage, index](HRESULT hr, LPCWSTR json) -> HRESULT {
                    require(SUCCEEDED(hr) && json, "get WebView2 history entries");
                    fprintf(stderr, "%s history: %s\n", stage, narrow(json).c_str());
                    recorded = index;
                    return S_OK;
                }).Get())), "request WebView2 history entries");
    }
    if (recorded != index) return std::nullopt;
    LPWSTR source = nullptr;
    BOOL can_back = FALSE, can_forward = FALSE;
    require(SUCCEEDED(child.webview->get_Source(&source)) && source, "read WebView2 source");
    std::string url = narrow(source);
    CoTaskMemFree(source);
    require(SUCCEEDED(child.webview->get_CanGoBack(&can_back)) &&
            SUCCEEDED(child.webview->get_CanGoForward(&can_forward)), "read WebView2 history flags");
    const EnginePage page{url, !!can_back, !!can_forward};
    fprintf(stderr, "%s engine=%s back=%d forward=%d SDK=%s back=%d forward=%d count=%d\n",
        stage, page.url.c_str(), page.back, page.forward, current.c_str(), back, forward, navigations);
    if (navigations)
        require(page.url == current && page.back == back && page.forward == forward, "SDK event matches WebView2");
    return page;
}

// A retry may have a prior entry. Observe the actual GoBack request even
// when the previous URI is refused by the child's navigation policy.
void observeBack(ChildWebView &child) {
    EventRegistrationToken token{};
    require(SUCCEEDED(child.webview->add_NavigationStarting(
        Callback<ICoreWebView2NavigationStartingEventHandler>(
            [](ICoreWebView2 *, ICoreWebView2NavigationStartingEventArgs *args) -> HRESULT {
                LPWSTR uri = nullptr;
                require(SUCCEEDED(args->get_NavigationId(&retry_back.id)), "read back navigation ID");
                require(SUCCEEDED(args->get_Uri(&uri)) && uri, "read back target");
                retry_back.target = narrow(uri);
                CoTaskMemFree(uri);
                BOOL cancelled = FALSE;
                require(SUCCEEDED(args->get_Cancel(&cancelled)), "read host navigation decision");
                retry_back.cancelled = !!cancelled;
                fprintf(stderr, "retry GoBack target=%s cancelled=%d\n", retry_back.target.c_str(), retry_back.cancelled);
                return S_OK;
            }).Get(), &token)), "observe back target");
    require(SUCCEEDED(child.webview->add_NavigationCompleted(
        Callback<ICoreWebView2NavigationCompletedEventHandler>(
            [](ICoreWebView2 *, ICoreWebView2NavigationCompletedEventArgs *args) -> HRESULT {
                UINT64 id = 0;
                require(SUCCEEDED(args->get_NavigationId(&id)) && id == retry_back.id, "matching back completion");
                BOOL success = FALSE;
                require(SUCCEEDED(args->get_IsSuccess(&success)), "read GoBack outcome");
                retry_back.succeeded = !!success;
                retry_back.completed = true;
                fprintf(stderr, "retry GoBack success=%d\n", retry_back.succeeded);
                return S_OK;
            }).Get(), &token)), "observe back completion");
}

// Observe the matching completion directly. A zero pending ID on its own
// could also mean the child hasn't started loading yet.
void observeFailure(ChildWebView &child) {
    const UINT64 first = child.pending_navigation;
    require(first != 0, "first request has a pending navigation");
    EventRegistrationToken token{};
    require(SUCCEEDED(child.webview->add_NavigationCompleted(
        Callback<ICoreWebView2NavigationCompletedEventHandler>(
            [first](ICoreWebView2 *, ICoreWebView2NavigationCompletedEventArgs *args) -> HRESULT {
                UINT64 id = 0;
                require(SUCCEEDED(args->get_NavigationId(&id)), "read navigation ID");
                if (id != first) return S_OK;
                BOOL success = TRUE;
                require(SUCCEEDED(args->get_IsSuccess(&success)) && !success, "first navigation must fail");
                first_failed = true;
                return S_OK;
            }).Get(), &token)), "observe initial navigation failure");
    require(SetEvent(drop_request), "release the offline request");
}

// Log the engine result even for downloads, stop and policy cancellations
// that deliberately do not become SDK errors.
void observeCompletions(ChildWebView &child) {
    EventRegistrationToken token{};
    require(SUCCEEDED(child.webview->add_NavigationCompleted(
        Callback<ICoreWebView2NavigationCompletedEventHandler>(
            [](ICoreWebView2 *, ICoreWebView2NavigationCompletedEventArgs *args) -> HRESULT {
                COREWEBVIEW2_WEB_ERROR_STATUS status{};
                BOOL success = FALSE;
                UINT64 id = 0;
                args->get_NavigationId(&id);
                args->get_IsSuccess(&success);
                args->get_WebErrorStatus(&status);
                int http = 0;
                ComPtr<ICoreWebView2NavigationCompletedEventArgs2> details;
                if (SUCCEEDED(args->QueryInterface(IID_ICoreWebView2NavigationCompletedEventArgs2,
                        reinterpret_cast<void **>(details.GetAddressOf()))))
                    details->get_HttpStatusCode(&http);
                fprintf(stderr, "WebView2 step %d id=%llu success=%d WebErrorStatus=%d HTTP=%d\n",
                    step.load(), static_cast<unsigned long long>(id), success, status, http);
                ++completions;
                return S_OK;
            }).Get(), &token)), "observe engine results");
    require(SUCCEEDED(child.webview->add_NavigationStarting(
        Callback<ICoreWebView2NavigationStartingEventHandler>(
            [](ICoreWebView2 *, ICoreWebView2NavigationStartingEventArgs *args) -> HRESULT {
                BOOL cancelled = FALSE;
                args->get_Cancel(&cancelled);
                LPWSTR uri = nullptr;
                if (SUCCEEDED(args->get_Uri(&uri)) && uri) {
                    const std::string target = narrow(uri);
                    fprintf(stderr, "WebView2 step %d target=%s cancelled=%d\n", step.load(), target.c_str(), cancelled);
                    if (cancelled && target == "https://blocked.invalid/") blocked = true;
                    CoTaskMemFree(uri);
                }
                return S_OK;
            }).Get(), &token)), "observe blocked link");
}

VOID CALLBACK advance(HWND, UINT, UINT_PTR timer, DWORD) {
    if (!main_ready) return;
    auto &child = fixture->webviews.at(webViewKey(1, "browser"));
    static bool observing_results = false;
    if (child.webview && !observing_results) {
        observeCompletions(child);
        observing_results = true;
    }
    switch (step.load()) {
        case 0: {
            child_ready = child.webview != nullptr;
            pending = child.pending_navigation;
            if (!child_ready || !attempted) return;
            static bool observing = false;
            if (!observing) {
                observeFailure(child);
                observing = true;
                return;
            }
            if (!first_failed || child.pending_navigation) return;
            if (!history(child, "failed A")) return;
            if (!error_reason) return;
            require(error_reason == NATIVE_SDK_WEBVIEW_ERROR_NETWORK, "connection closed before response is a network error");
            require(!navigations && !child.committed && current.empty() && title.empty() && !loading &&
                    failed_url == origin + "/a", "first failure has no committed page");
            online = true;
            action(NATIVE_SDK_RELOAD);
            break;
        }
        case 1: {
            if (!navigations || !timer_ran || child.pending_navigation || loading || title != "Page") return;
            require(saw_start && !error_reason, "normal load completed and cleared errors");
            if (retry && !main_navigations) return;
            const auto page = history(child, retry ? "retry A" : "direct A");
            if (!page) return;
            require(!popups, "script popup ignored");
            if (retry) {
                require(first_failed && child.committed && main_navigations > 0, "one successful recovery");
                retry_back.available = page->back;
                expectPage("/a", retry_back.available, false, 1);
                fprintf(stderr, "retry A reload report=%d\n", retry_reload_seen);
                observeBack(child);
                action(NATIVE_SDK_GO_BACK);
            } else {
                expectPage("/a", false, false, 1);
                click(child, 20);
            }
            break;
        }
        case 2:
            if (retry) {
                if (child.pending_navigation || (retry_back.available && !retry_back.completed)) return;
                const auto page = history(child, "back from retry A");
                if (!page) return;
                if (!retry_back.available) {
                    require(!retry_back.id, "empty history starts no navigation");
                    expectPage("/a", false, false, 1);
                } else if (retry_back.succeeded) {
                    require(!retry_back.cancelled && page->url == retry_back.target, "GoBack reached its target");
                    // The fixture has only ever requested /a in this WebView.
                    expectPage("/a", page->back, true, 2);
                } else {
                    require(retry_back.cancelled && !webViewAllowsNavigation(fixture, child, retry_back.target),
                        "only a policy-blocked GoBack may fail");
                    expectPage("/a", true, false, 1);
                }
                KillTimer(nullptr, timer);
                native_sdk_windows_stop(fixture);
                break;
            }
            if (navigations < 2 || title != "Page") return;
            if (!stopped) {
                require(loading && !error_reason, "site 404 committed with a hanging image");
                if (!history(child, "direct A to B")) return;
                expectPage("/b", true, false, 2);
                action(NATIVE_SDK_STOP);
                stopped = true;
                return;
            }
            if (loading) return;
            require(!error_reason && current == origin + "/b" && title == "Page", "stop kept the new document");
            action(NATIVE_SDK_STOP); // idle
            action(NATIVE_SDK_RELOAD);
            break;
        case 3:
            if (!b_reloads || child.pending_navigation) return;
            if (!history(child, "reload B")) return;
            expectPage("/b", true, false, 2);
            action(NATIVE_SDK_GO_BACK);
            break;
        case 4:
            if (navigations < 3) return;
            if (!history(child, "back from B")) return;
            expectPage("/a", false, true, 3);
            action(NATIVE_SDK_GO_FORWARD);
            break;
        case 5:
            if (navigations < 4) return;
            if (!history(child, "forward to B")) return;
            expectPage("/b", true, false, 4);
            child.webview->ExecuteScript(L"history.pushState({},'', '/state')", nullptr);
            break;
        case 6:
            if (navigations < 5) return;
            expectPage("/state", true, false, 5);
            action(NATIVE_SDK_GO_BACK);
            break;
        case 7:
            if (navigations < 6) return;
            expectPage("/b", true, true, 6);
            click(child, 60);
            break;
        case 8:
            if (!popups) return;
            click(child, 100);
            break;
        case 9:
            if (popups < 2) return;
            child.webview->ExecuteScript(L"document.querySelector('input').value='kept';send('saved')", nullptr);
            break;
        case 10: {
            if (!saved) return;
            visible(false);
            auto &main = fixture->webviews.at(webViewKey(1, "main"));
            require(ChildWindowFromPointEx(GetParent(child.hwnd), POINT{50, 50}, CWP_SKIPINVISIBLE) == main.hwnd, "main receives hit");
            click(main, 50);
            break;
        }
        case 11:
            if (!main_clicked) return;
            visible(true);
            child.webview->ExecuteScript(L"send(document.querySelector('input').value==='kept'?'restored':'lost')", nullptr);
            break;
        case 12:
            if (!restored || main_navigations < navigation_events || main_popups < 2) return;
            require(main_navigations == navigation_events && main_popups == 2, "main receives both events exactly once");
            expectPage("/b", true, true, 6);
            require(popups == 2 && b_reloads == 1, "two popups, one /b reload");
            action(NATIVE_SDK_STOP);
            break;
        case 13:
            if (loading) return;
            child.webview->ExecuteScript(L"document.title='Edited'", nullptr);
            break;
        case 14:
            if (title != "Edited") return;
            click(child, 180);
            break;
        case 15:
            if (!downloaded || loading) return;
            require(!error_reason && title == "Edited", "download kept page");
            completions = 0;
            child.webview->ExecuteScript(L"location.href='/204'", nullptr);
            break;
        case 16:
            if (!completions || loading) return;
            require(!error_reason && title == "Edited", "204 kept page");
            blocked = false;
            child.webview->ExecuteScript(L"location.href='https://blocked.invalid/'", nullptr);
            break;
        case 17:
            if (!blocked || loading) return;
            require(!error_reason && title == "Edited" && current == origin + "/b", "policy kept page");
            child.webview->ExecuteScript(L"location.href='/empty'", nullptr);
            break;
        case 18:
            if (current != origin + "/empty" || loading) return;
            require(title.empty() && !error_reason, "untitled page");
            child.webview->ExecuteScript(L"location.href='/missing'", nullptr);
            break;
        case 19:
            if (current != origin + "/missing" || title != "Missing" || loading) return;
            require(!error_reason, "completed site 404");
            require(SUCCEEDED(child.webview->Navigate(widen(retry_origin + "/retry").c_str())), "connect to closed port");
            break;
        case 20:
            if (!error_reason) return;
            require(error_reason == NATIVE_SDK_WEBVIEW_ERROR_NETWORK && failed_url == retry_origin + "/retry" &&
                    !loading && current == origin + "/missing" && title == "Missing", "network error kept last page");
            require(listen(retry_listener, 8) == 0, "start retry server");
            recovery = std::thread(serve, retry_listener);
            action(NATIVE_SDK_RELOAD);
            break;
        case 21:
            if (current != retry_origin + "/retry" || title != "Page" || loading) return;
            require(!error_reason && failed_url.empty(), "successful retry");
            KillTimer(nullptr, timer);
            native_sdk_windows_stop(fixture);
            break;
    }
    ++step;
}

void event(void *, const WindowsEvent *e) {
    if (e->kind == kStart) {
        const char html[] = R"HTML(<body style="height:100vh" onclick="chrome.webview.postMessage('main')">main<script>
            if (!window.zero) chrome.webview.postMessage('main bridge missing');
            for (const name of ['webview:navigate','webview:new-window'])
                zero.on(name, () => chrome.webview.postMessage(name));
            chrome.webview.postMessage('ready');
        </script></body>)HTML";
        require(native_sdk_windows_load_window_webview(fixture, 1, html, sizeof(html) - 1, 0, nullptr, 0, nullptr, 0, nullptr, 0, 0) == 1, "main");
        const auto &main = fixture->webviews.at(webViewKey(1, "main"));
        require(webViewAllowsNavigation(fixture, main, "data:text/html,main"), "main policy allows inline HTML");
        require(SetTimer(nullptr, 0, 50, advance) != 0, "driver");
    } else if (e->kind == kWebViewDownload) {
        if (std::string(e->download_url, e->download_url_len) == origin + "/download") downloaded = true;
    } else if (e->kind == kWebViewProcessGone) {
        fprintf(stderr, "WebView %.*s exited: reason=%d code=%lld\n", static_cast<int>(e->view_label_len),
            e->view_label, e->process_gone_reason, static_cast<long long>(e->process_code));
        require(false, "WebView process failed");
    } else if (e->kind == kWebViewNavigation || e->kind == kWebViewNewWindow) {
        require(e->window_id == 1 && std::string(e->view_label, e->view_label_len) == "browser", "child identity");
        std::string url(e->webview_url, e->webview_url_len);
        if (e->kind == kWebViewNavigation) {
            ++navigation_events;
            loading = e->webview_loading;
            if (loading && url.empty()) saw_start = true;
            title.assign(e->webview_title, e->webview_title_len);
            failed_url.assign(e->webview_error_url, e->webview_error_url_len);
            error_reason = e->webview_error_reason;
            fprintf(stderr, "load step=%d url=%s loading=%d title=[%s] error=%d %s\n",
                step.load(), url.c_str(), loading, title.c_str(), error_reason, failed_url.c_str());
            if (url == origin + "/empty") require(title.empty(), "never pair new URL with old or synthesized title");
            if (error_reason) require((retry && step == 0) || (!retry && step == 20), "unexpected load error");
            if (url != current || back != e->can_go_back || forward != e->can_go_forward) ++navigations;
            current = url;
            back = e->can_go_back;
            forward = e->can_go_forward;
            fprintf(stderr, "%s SDK event %d: %s back=%d forward=%d\n",
                retry ? "retry" : "direct", navigations, current.c_str(), back, forward);
        } else {
            require(url == origin + (popups ? "/button" : "/link"), "popup target and gesture");
            ++popups;
        }
        const char *name = e->kind == kWebViewNavigation ? "webview:navigate" : "webview:new-window";
        native_sdk_windows_emit_window_event(fixture, 1, name, strlen(name), "{}", 2);
    }
}
} // namespace

int main(int argc, char **argv) {
    retry = argc == 2 && strcmp(argv[1], "--retry") == 0;
    require(argc == 1 || retry, "expected no arguments or --retry");
    online = !retry;
    step = retry ? 0 : 1;
    WSADATA data;
    require(WSAStartup(MAKEWORD(2, 2), &data) == 0, "winsock");
    SOCKET listener = socket(AF_INET, SOCK_STREAM, 0);
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    int length = sizeof(addr);
    require(bind(listener, reinterpret_cast<sockaddr *>(&addr), length) == 0 && listen(listener, 8) == 0 &&
        getsockname(listener, reinterpret_cast<sockaddr *>(&addr), &length) == 0, "loopback");
    origin = "http://127.0.0.1:" + std::to_string(ntohs(addr.sin_port));
    retry_listener = socket(AF_INET, SOCK_STREAM, 0);
    addr.sin_port = 0;
    require(bind(retry_listener, reinterpret_cast<sockaddr *>(&addr), length) == 0 &&
        getsockname(retry_listener, reinterpret_cast<sockaddr *>(&addr), &length) == 0, "reserve closed port");
    retry_origin = "http://127.0.0.1:" + std::to_string(ntohs(addr.sin_port));
    drop_request = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    HANDLE done = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    require(done && drop_request, "startup events");
    std::thread server(serve, listener);
    std::thread watchdog([done] { require(WaitForSingleObject(done, 90000) == WAIT_OBJECT_0, "timeout"); });
    fixture = native_sdk_windows_create("history", 7, "History", 7, "dev.native.history", 18,
        nullptr, 0, "main", 4, 0, 0, 640, 480, 0, 0, 0, 1, 0, 0, 0, 2, 0);
    require(fixture != nullptr, "create host");
    // NavigateToString uses the inline origin. A listed child's policy
    // grants nothing to the main page that installs the event listeners.
    const char main_origin[] = "zero://inline";
    native_sdk_windows_set_security_policy(fixture, main_origin, sizeof(main_origin) - 1, nullptr, 0, 0);
    fixture->webview_downloads = kWebViewDownloadsDeny;
    const char *origins[] = {origin.c_str(), retry_origin.c_str()};
    const native_sdk_webview_policy_t policy = {"browser", origins, 2, {}};
    native_sdk_windows_set_webview_security(fixture, &policy, 1);
    native_sdk_windows_set_bridge_callback(fixture, bridge, nullptr);
    native_sdk_windows_run(fixture, event, nullptr);
    require(step == (retry ? 3 : 22), "all steps completed");
    native_sdk_windows_destroy(fixture);
    closesocket(listener);
    server.join();
    closesocket(retry_listener);
    if (recovery.joinable()) recovery.join();
    CloseHandle(drop_request);
    WSACleanup();
    SetEvent(done);
    watchdog.join();
    CloseHandle(done);
    puts("PASS: Windows child navigation");
    return 0;
}
