// A runtime exposing only the original ICoreWebView2 method must support
// the same title reads as a current one. In particular there is no
// QueryInterface or ExecuteScriptWithResult here.
#include "webview_title.h"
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
    std::puts("PASS: base WebView2 title reads");
}
