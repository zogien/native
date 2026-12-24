// A runtime exposing only the original ICoreWebView2 method must support
// the same title reads as a current one. In particular there is no
// QueryInterface or ExecuteScriptWithResult here.
#include "webview_protocol.h"
#include <cstdio>
#include <cstdlib>

static void check(bool ok, const char *name) {
    if (!ok) {
        std::fprintf(stderr, "FAIL: %s\n", name);
        std::exit(1);
    }
}

struct BaseWebView {
    const wchar_t *reply;
    bool CallDevToolsProtocolMethod(std::wstring_view method, std::wstring_view params, std::wstring *title) {
        check(method == L"Runtime.evaluate", "base protocol call");
        check(params.find(LR"("expression":"document.title")") != params.npos, "read actual DOM title");
        check(params.find(LR"("userGesture":false)") != params.npos, "no user activation");
        return webViewTitleValue(reply, *title);
    }
};

static void testRefusal() {
    constexpr auto target = L"http://127.0.0.1:1234/page#section";
    constexpr auto frame = LR"({"frameTree":{"frame":{"loaderId":"abc","unreachableUrl":"http://127.0.0.1:1234/page"}}})";
    constexpr auto refused = LR"({"requestId":"abc","type":"Document","errorText":"net::ERR_CONNECTION_REFUSED"})";
    WebViewRefusal evidence;
    check(!evidence.confirmed(), "unknown status alone is not a refusal");
    evidence.loadingFailed(refused);
    evidence.readFrameTree(frame, L"http://127.0.0.1:1234/elsewhere");
    check(!evidence.confirmed(), "unrelated target");
    evidence.readFrameTree(LR"({"frame":{"parentId":"top","loaderId":"abc","unreachableUrl":"http://127.0.0.1:1234/page"}})", target);
    check(!evidence.confirmed(), "subframe");
    evidence.readFrameTree(LR"({"frameTree":{"frame":{"loaderId":"abc"},"childFrames":[{"frame":{"unreachableUrl":"http://127.0.0.1:1234/page"}}]}})", target);
    check(!evidence.confirmed(), "ignore a child frame's failed URL");
    evidence.readFrameTree(frame, target);
    check(evidence.confirmed(), "refusal matches main document without fragment");

    evidence = {};
    evidence.readFrameTree(frame, target);
    check(!evidence.confirmed(), "no refusal carried into retry");
    evidence.loadingFailed(LR"({"requestId":"abc","type":"Image","errorText":"net::ERR_CONNECTION_REFUSED"})");
    check(!evidence.confirmed(), "failed subresource");
    evidence.loadingFailed(LR"({"requestId":"abc","type":"Document","errorText":"net::ERR_ABORTED"})");
    check(!evidence.confirmed(), "cancelled request");
    evidence.loadingFailed(LR"({"requestId":"def","type":"Document","errorText":"net::ERR_CONNECTION_REFUSED"})");
    check(!evidence.confirmed(), "different request");
    evidence.loadingFailed(refused);
    check(evidence.confirmed(), "frame tree before network event");
}

int main() {
    BaseWebView engine{LR"({"result":{"type":"string","value":"Page"}})"};
    std::wstring title;
    check(requestWebViewTitle(&engine, &title) && title == L"Page", "initial title");
    engine.reply = LR"({"result":{"type":"string", "value" : "A \"quote\" \\ \u754C \uD83D\uDE00"}})";
    check(requestWebViewTitle(&engine, &title) &&
        title == std::wstring(L"A \"quote\" \\ \u754C ") + wchar_t(0xd83d) + wchar_t(0xde00), "updated UTF-16 title");
    engine.reply = LR"({"result":{"type":"string","value":""}})";
    check(requestWebViewTitle(&engine, &title) && title.empty(), "empty title clears the previous one");
    engine.reply = LR"({"result":{"type":"undefined"}})";
    check(!requestWebViewTitle(&engine, &title), "no result during a document change");
    engine.reply = LR"({"exceptionDetails":{},"result":{"value":"ignored"}})";
    check(!requestWebViewTitle(&engine, &title), "failed evaluation");
    engine.reply = LR"({"result":{"value":"\u0)";
    check(!requestWebViewTitle(&engine, &title), "truncated escape");
    testRefusal();
    std::puts("PASS: base WebView2 title reads and refused navigation evidence");
}
