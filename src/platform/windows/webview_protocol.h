#pragma once

#include <string>
#include <string_view>

// Extract a string field with a unique key in the protocol messages below.
// Decode UTF-16 before narrowing so escaped surrogate pairs stay intact.
static bool webViewProtocolString(std::wstring_view json, std::wstring_view key, std::wstring &value) {
    const size_t field = json.find(key);
    if (field == json.npos) return false;
    size_t i = json.find_first_not_of(L" \r\n\t", field + key.size());
    if (i == json.npos || json[i] != L':') return false;
    i = json.find_first_not_of(L" \r\n\t", i + 1);
    if (i == json.npos || json[i++] != L'"') return false;
    value.clear();
    while (i < json.size()) {
        wchar_t ch = json[i++];
        if (ch == L'"') return true;
        if (ch == L'\\') {
            if (i == json.size()) return false;
            ch = json[i++];
            switch (ch) {
                case L'"': case L'\\': case L'/': break;
                case L'b': ch = L'\b'; break;
                case L'f': ch = L'\f'; break;
                case L'n': ch = L'\n'; break;
                case L'r': ch = L'\r'; break;
                case L't': ch = L'\t'; break;
                case L'u': {
                    if (json.size() - i < 4) return false;
                    unsigned code = 0;
                    for (int n = 0; n < 4; ++n) {
                        const wchar_t digit = json[i++];
                        if (digit >= L'0' && digit <= L'9') code = code * 16 + (digit - L'0');
                        else if (digit >= L'a' && digit <= L'f') code = code * 16 + (digit - L'a' + 10);
                        else if (digit >= L'A' && digit <= L'F') code = code * 16 + (digit - L'A' + 10);
                        else return false;
                    }
                    ch = static_cast<wchar_t>(code);
                    break;
                }
                default: return false;
            }
        }
        value.push_back(ch);
    }
    return false;
}

static bool webViewTitleValue(std::wstring_view json, std::wstring &title) {
    return json.find(L"\"exceptionDetails\"") == json.npos && webViewProtocolString(json, L"\"value\"", title);
}

// Network.loadingFailed has a request id but no frame or URL. The error
// document in Page.getFrameTree supplies the same id as loaderId and the
// failed target as unreachableUrl. Keep only ids for this navigation.
struct WebViewRefusal {
    std::wstring refused_request;
    std::wstring error_loader;

    void loadingFailed(std::wstring_view json) {
        if (confirmed()) return;
        std::wstring type, error, request;
        if (webViewProtocolString(json, L"\"type\"", type) && type == L"Document" &&
            webViewProtocolString(json, L"\"errorText\"", error) && error == L"net::ERR_CONNECTION_REFUSED" &&
            webViewProtocolString(json, L"\"requestId\"", request))
            refused_request = request;
    }

    void readFrameTree(std::wstring_view json, std::wstring_view pending_url) {
        // Only the root frame can identify a failed top-level navigation.
        json = json.substr(0, json.find(L"\"childFrames\""));
        if (confirmed() || json.find(L"\"parentId\"") != json.npos) return;
        std::wstring url, loader;
        if (webViewProtocolString(json, L"\"unreachableUrl\"", url) &&
            std::wstring_view(url).substr(0, url.find(L'#')) == pending_url.substr(0, pending_url.find(L'#')) &&
            webViewProtocolString(json, L"\"loaderId\"", loader))
            error_loader = loader;
    }

    bool confirmed() const {
        return !refused_request.empty() && refused_request == error_loader;
    }
};

// DocumentTitle supplies a display name even for untitled pages. Read the
// DOM title through the base WebView2 interface on every runtime. Unlike
// ExecuteScript, this explicitly avoids granting the page user activation
// that its timers could consume to open a window.
template <class WebView, class Handler>
static auto requestWebViewTitle(WebView *engine, Handler *handler) {
    return engine->CallDevToolsProtocolMethod(L"Runtime.evaluate",
        LR"({"expression":"document.title","returnByValue":true,"silent":true,"userGesture":false})", handler);
}
