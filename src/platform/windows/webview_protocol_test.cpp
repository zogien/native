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

using Result = WebViewDocumentResult;

static void testRefusal() {
    // WebView2 generated a separate error document for each of these
    // connections. Preserve the request/loader pairs seen in Windows CI.
    WebViewNavigationEvidence evidence;
    evidence.begin(L"http://127.0.0.1:49550/loads");
    evidence.requestWillBeSent(LR"({"requestId":"C4364D29A5B0DF8BF2482AB5B2CC2484","frameId":"main",
        "request":{"url":"http://127.0.0.1:49550/loads"},"initiator":{"type":"other"},"type":"Document"})");
    evidence.loadingFailed(LR"({"requestId":"C4364D29A5B0DF8BF2482AB5B2CC2484","type":"Document","errorText":"net::ERR_CONNECTION_REFUSED"})");
    evidence.readFrameTree(LR"({"frameTree":{"frame":{"id":"main","loaderId":"9813D3246B728B900297BF5AB38A35DC",
        "unreachableUrl":"http://127.0.0.1:49550/loads"}}})");
    check(evidence.result == Result::refused, "first refusal with different error page loader");

    evidence.begin(L"http://127.0.0.1:49565/retry#section");
    evidence.requestWillBeSent(LR"({"requestId":"F2DEC7BD8A0562CB13CC88C9F169F216","type":"Document","frameId":"main",
        "request":{"url":"http://127.0.0.1:49565/retry"}})");
    evidence.loadingFailed(LR"({"requestId":"F2DEC7BD8A0562CB13CC88C9F169F216","type":"Document","errorText":"net::ERR_CONNECTION_REFUSED"})");
    evidence.readFrameTree(LR"({"frameTree":{"frame":{"id":"main","loaderId":"C2391AA707668875B157E5A7AD7382B2",
        "unreachableUrl":"http://127.0.0.1:49565/retry"}}})");
    check(evidence.result == Result::refused, "later refusal without URL fragment");
}

static void testRequestIsolation() {
    constexpr auto target = L"http://localhost/a";
    constexpr auto request = LR"({"requestId":"new","frameId":"main","type":"Document","request":{"url":"http://localhost/a"}})";
    constexpr auto refused = LR"({"requestId":"new","type":"Document","errorText":"net::ERR_CONNECTION_REFUSED"})";
    constexpr auto tree = LR"({"frameTree":{"frame":{"id":"main","loaderId":"other","unreachableUrl":"http://localhost/a"}}})";
    WebViewNavigationEvidence evidence;
    evidence.begin(target);
    evidence.requestWillBeSent(LR"({"requestId":"old","frameId":"main","type":"Document","request":{"url":"http://localhost/a"}})");
    evidence.begin(target);
    evidence.requestWillBeSent(request);
    evidence.loadingFailed(LR"({"requestId":"old","type":"Document","errorText":"net::ERR_CONNECTION_REFUSED"})");
    evidence.readFrameTree(tree);
    check(evidence.result == Result::unknown, "late refusal from a previous attempt at the same URL");

    evidence.requestWillBeSent(LR"({"requestId":"sub","frameId":"child","type":"Document","request":{"url":"http://localhost/a"}})");
    evidence.loadingFailed(LR"({"requestId":"sub","type":"Document","errorText":"net::ERR_CONNECTION_REFUSED"})");
    evidence.requestWillBeSent(LR"({"requestId":"img","frameId":"main","type":"Image","request":{"url":"http://localhost/a"}})");
    evidence.loadingFailed(LR"({"requestId":"img","type":"Image","errorText":"net::ERR_CONNECTION_REFUSED"})");
    evidence.loadingFailed(LR"({"requestId":"new","type":"Image","errorText":"net::ERR_CONNECTION_REFUSED"})");
    evidence.readFrameTree(tree);
    check(evidence.result == Result::unknown, "subframe and image failures are unrelated");
    evidence.loadingFailed(refused);
    evidence.readFrameTree(LR"({"frameTree":{"frame":{"id":"main","unreachableUrl":"http://localhost/b"},
        "childFrames":[{"frame":{"id":"child","unreachableUrl":"http://localhost/a"}}]}})");
    check(evidence.result == Result::unknown, "only the root error target counts");
    evidence.readFrameTree(tree);
    check(evidence.result == Result::refused, "main request survived unrelated failures");
    evidence.begin(L"http://localhost/b");
    evidence.requestWillBeSent(request);
    evidence.loadingFailed(refused);
    evidence.readFrameTree(LR"({"frameTree":{"frame":{"id":"main","unreachableUrl":"http://localhost/b"}}})");
    check(evidence.result == Result::unknown, "failed request must match the pending target");
}

static void testInterruption() {
    // Downloads and 204 leave the previous document in the main frame.
    constexpr auto tree = LR"({"frameTree":{"frame":{"id":"main","url":"http://localhost/previous"}}})";
    constexpr auto request = LR"({"requestId":"r","type":"Document","frameId":"main","request":{"url":"http://localhost/link"}})";
    constexpr auto aborted = LR"({"requestId":"r","type":"Document","errorText":"net::ERR_ABORTED","canceled":true})";
    WebViewNavigationEvidence evidence;
    auto start = [&] {
        evidence.begin(L"http://localhost/link");
        evidence.requestWillBeSent(request);
    };
    start();
    evidence.responseReceived(LR"({"requestId":"r","type":"Document","response":{"status":200,
        "headers":{"Content-Disposition":"attachment; filename=test.txt"}}})");
    evidence.loadingFailed(aborted);
    evidence.readFrameTree(tree);
    check(evidence.result == Result::attachment, "download before DownloadStarting");
    start();
    evidence.responseReceived(LR"({"requestId":"r","type":"Document","response":{"status": 204}})");
    evidence.readFrameTree(tree);
    check(evidence.result == Result::no_content, "204 even without a WebView2 HTTP status");
    start();
    evidence.loadingFailed(aborted);
    evidence.readFrameTree(tree);
    check(evidence.result == Result::cancelled, "Chromium canceled the document");
    start();
    evidence.responseReceived(LR"({"requestId":"old","type":"Document","response":{"status":204}})");
    evidence.loadingFailed(LR"({"requestId":"old","type":"Document","errorText":"net::ERR_ABORTED","canceled":true})");
    evidence.readFrameTree(tree);
    check(evidence.result == Result::unknown, "no cancellation evidence for the current document");
    evidence.loadingFailed(LR"({"requestId":"r","type":"Document","errorText":"net::ERR_CONNECTION_ABORTED","canceled":false})");
    evidence.loadingFailed(aborted);
    evidence.readFrameTree(tree);
    check(evidence.result == Result::failed, "a transport abort is a failure even after a cancellation");
    start();
    evidence.responseReceived(LR"({"requestId":"r","type":"Document","response":{"status":200,
        "headers":{"content-DISPOSITION":" AttAchment; filename=report"}}})");
    evidence.readFrameTree(tree);
    check(evidence.result == Result::attachment, "header names and disposition types ignore ASCII case");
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
    testRequestIsolation();
    testInterruption();
    std::puts("PASS: base WebView2 title reads, refused requests and navigation interruptions");
}
