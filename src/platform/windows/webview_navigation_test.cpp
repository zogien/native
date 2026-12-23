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
std::string origin;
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
<style>a,button{position:absolute;left:0;width:200px;height:40px}</style>
<a href="/b" style="top:0">next</a>
<a href="/link" target="_blank" style="top:40px">popup</a>
<button onclick="window.open('/button')" style="top:80px">open</button>
<input id="text" style="position:absolute;top:130px">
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
        while (received < 7) {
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
            const auto &reply = received >= 7 && memcmp(request, "GET /b ", 7) == 0 ? unfinished : response;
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

VOID CALLBACK advance(HWND, UINT, UINT_PTR timer, DWORD) {
    if (!main_ready) return;
    auto &child = fixture->webviews.at(webViewKey(1, "browser"));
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
            require(!navigations && !child.committed, "failed first page emitted nothing");
            online = true;
            action(NATIVE_SDK_RELOAD);
            break;
        }
        case 1: {
            if (!navigations || !timer_ran || child.pending_navigation) return;
            if (retry && !main_navigations) return;
            const auto page = history(child, retry ? "retry A" : "direct A");
            if (!page) return;
            require(!popups, "script popup ignored");
            if (retry) {
                require(first_failed && child.committed && main_navigations == 1, "one successful recovery");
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
            if (navigations < 2) return;
            if (!history(child, "direct A to B")) return;
            expectPage("/b", true, false, 2);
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
            if (!restored || main_navigations < 6 || main_popups < 2) return;
            require(main_navigations == 6 && main_popups == 2, "main receives both events exactly once");
            expectPage("/b", true, true, 6);
            require(popups == 2 && b_reloads == 1, "two popups, one /b reload");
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
    } else if (e->kind == kWebViewProcessGone) {
        fprintf(stderr, "WebView %.*s exited: reason=%d code=%lld\n", static_cast<int>(e->view_label_len),
            e->view_label, e->process_gone_reason, static_cast<long long>(e->process_code));
        require(false, "WebView process failed");
    } else if (e->kind == kWebViewNavigation || e->kind == kWebViewNewWindow) {
        require(e->window_id == 1 && std::string(e->view_label, e->view_label_len) == "browser", "child identity");
        std::string url(e->webview_url, e->webview_url_len);
        if (e->kind == kWebViewNavigation) {
            ++navigations;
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
    const char *origins[] = {origin.c_str()};
    const native_sdk_webview_policy_t policy = {"browser", origins, 1, {}};
    native_sdk_windows_set_webview_security(fixture, &policy, 1);
    native_sdk_windows_set_bridge_callback(fixture, bridge, nullptr);
    native_sdk_windows_run(fixture, event, nullptr);
    require(step == (retry ? 3 : 13), "all steps completed");
    native_sdk_windows_destroy(fixture);
    closesocket(listener);
    server.join();
    CloseHandle(drop_request);
    WSACleanup();
    SetEvent(done);
    watchdog.join();
    CloseHandle(done);
    puts("PASS: Windows child navigation");
    return 0;
}
