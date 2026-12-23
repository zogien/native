/* A real WebView2 child with a deliberately unavailable first page. Drive
 * links with CDP mouse input so IsUserInitiated distinguishes the timer. */
#define NOMINMAX
#include <winsock2.h>
#include "webview2_host.cpp"

namespace {
template <> struct WebView2HandlerIid<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler> {
    static const GUID &value() { return IID_ICoreWebView2CallDevToolsProtocolMethodCompletedHandler; }
};

Host *fixture;
std::string origin;
std::atomic<bool> online{false}, attempted{false};
std::atomic<int> step{0};
int navigations = 0, popups = 0, reloads = 0;
int main_navigations = 0, main_popups = 0;
bool main_ready = false;
bool timer_ran = false, saved = false, restored = false, main_clicked = false;
std::string current;
bool back, forward;

void require(bool ok, const char *message) {
    if (ok) return;
    fprintf(stderr, "FAIL at step %d: %s\n", step.load(), message);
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
for(const name of ['webview:navigate','webview:new-window']) zero.on(name,()=>send('leaked'))
if(performance.getEntriesByType('navigation')[0].type==='reload') send('reload:'+location.pathname)
if(location.pathname==='/a') setTimeout(()=>{window.open('/auto');send('timer')},50)
</script>)HTML";
    const std::string response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: " +
        std::to_string(body.size()) + "\r\n\r\n" + body;
    for (;;) {
        SOCKET client = accept(listener, nullptr, nullptr);
        if (client == INVALID_SOCKET) return;
        DWORD timeout = 1000;
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, reinterpret_cast<const char *>(&timeout), sizeof(timeout));
        char request[4096];
        if (recv(client, request, sizeof(request), 0) > 0) {
            if (online) send(client, response.data(), static_cast<int>(response.size()), 0);
            else attempted = true;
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

void bridge(void *, uint64_t, const char *, size_t, const char *bytes, size_t length, const char *, size_t) {
    std::string message(bytes, length);
    if (message == "timer") timer_ran = true;
    else if (message == "ready") main_ready = true;
    else if (message == "webview:navigate") ++main_navigations;
    else if (message == "webview:new-window") ++main_popups;
    else if (message == "reload:/b") ++reloads;
    else if (message == "saved") saved = true;
    else if (message == "restored") restored = true;
    else if (message == "main") main_clicked = true;
    else require(false, "wrong page reloaded, state lost, or child received a private event");
}

void expectPage(const char *path, bool can_back, bool can_forward, int count) {
    require(current == origin + path && back == can_back && forward == can_forward, "committed URL and history flags");
    require(navigations == count, "one event per state change");
}

VOID CALLBACK advance(HWND, UINT, UINT_PTR timer, DWORD) {
    auto &child = fixture->webviews.at(webViewKey(1, "browser"));
    switch (step.load()) {
        case 0:
            if (!main_ready || !attempted || child.pending_navigation) return;
            require(!navigations && !child.committed, "failed first page emitted nothing");
            online = true;
            action(NATIVE_SDK_RELOAD);
            break;
        case 1:
            if (!navigations || !timer_ran) return;
            expectPage("/a", false, false, 1);
            require(!popups, "script popup ignored");
            click(child, 20);
            break;
        case 2:
            if (navigations < 2) return;
            expectPage("/b", true, false, 2);
            action(NATIVE_SDK_RELOAD);
            break;
        case 3:
            if (!reloads || child.pending_navigation) return;
            expectPage("/b", true, false, 2);
            action(NATIVE_SDK_GO_BACK);
            break;
        case 4:
            if (navigations < 3) return;
            expectPage("/a", false, true, 3);
            action(NATIVE_SDK_GO_FORWARD);
            break;
        case 5:
            if (navigations < 4) return;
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
            require(popups == 2 && reloads == 1, "two popups, one reload");
            KillTimer(nullptr, timer);
            native_sdk_windows_stop(fixture);
            break;
    }
    ++step;
}

void event(void *, const WindowsEvent *e) {
    if (e->kind == kStart) {
        const char html[] = R"HTML(<body style="height:100vh" onclick="chrome.webview.postMessage('main')">main<script>
            for (const name of ['webview:navigate','webview:new-window'])
                zero.on(name, () => chrome.webview.postMessage(name));
            chrome.webview.postMessage('ready');
        </script></body>)HTML";
        require(native_sdk_windows_load_window_webview(fixture, 1, html, sizeof(html)-1, 0, nullptr, 0, nullptr, 0, nullptr, 0, 0), "main");
        const auto url = origin + "/a";
        require(native_sdk_windows_create_webview(fixture, 1, "browser", 7, url.c_str(), url.size(), 0, 0, 320, 220, 1, 0, 1), "child");
        require(SetTimer(nullptr, 0, 50, advance) != 0, "driver");
    } else if (e->kind == kWebViewNavigation || e->kind == kWebViewNewWindow) {
        require(e->window_id == 1 && std::string(e->view_label, e->view_label_len) == "browser", "child identity");
        std::string url(e->webview_url, e->webview_url_len);
        if (e->kind == kWebViewNavigation) {
            ++navigations;
            current = url;
            back = e->can_go_back;
            forward = e->can_go_forward;
        } else {
            require(url == origin + (popups ? "/button" : "/link"), "popup target and gesture");
            ++popups;
        }
        const char *name = e->kind == kWebViewNavigation ? "webview:navigate" : "webview:new-window";
        native_sdk_windows_emit_window_event(fixture, 1, name, strlen(name), "{}", 2);
    }
}
} // namespace

int main() {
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
    std::thread server(serve, listener);
    HANDLE done = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    std::thread watchdog([done] { require(WaitForSingleObject(done, 90000) == WAIT_OBJECT_0, "timeout"); });
    fixture = native_sdk_windows_create("history", 7, "History", 7, "dev.native.history", 18,
        nullptr, 0, "main", 4, 0, 0, 640, 480, 0, 0, 0, 1, 0, 0, 0, 2, 0);
    require(fixture != nullptr, "create host");
    const char *origins[] = {origin.c_str()};
    const native_sdk_webview_policy_t policy = {"browser", origins, 1, {}};
    native_sdk_windows_set_webview_security(fixture, &policy, 1);
    native_sdk_windows_set_bridge_callback(fixture, bridge, nullptr);
    native_sdk_windows_run(fixture, event, nullptr);
    require(step == 13, "all steps completed");
    native_sdk_windows_destroy(fixture);
    closesocket(listener);
    server.join();
    WSACleanup();
    SetEvent(done);
    watchdog.join();
    CloseHandle(done);
    puts("PASS: Windows child navigation");
    return 0;
}
