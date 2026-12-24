#pragma once

#include <string>
#include <string_view>

// Runtime.evaluate returns one JSON string in result.value. Decode the
// UTF-16 code units before narrowing so escaped surrogate pairs stay intact.
static bool webViewTitleValue(std::wstring_view json, std::wstring &title) {
    constexpr std::wstring_view key = L"\"value\"";
    const size_t field = json.find(key);
    if (field == json.npos || json.find(L"\"exceptionDetails\"") != json.npos) return false;
    size_t i = json.find_first_not_of(L" \r\n\t", field + key.size());
    if (i == json.npos || json[i] != L':') return false;
    i = json.find_first_not_of(L" \r\n\t", i + 1);
    if (i == json.npos || json[i++] != L'"') return false;
    title.clear();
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
        title.push_back(ch);
    }
    return false;
}

// DocumentTitle supplies a display name even for untitled pages. Read the
// DOM title through the base WebView2 interface on every runtime. Unlike
// ExecuteScript, this explicitly avoids granting the page user activation
// that its timers could consume to open a window.
template <class WebView, class Handler>
static auto requestWebViewTitle(WebView *engine, Handler *handler) {
    return engine->CallDevToolsProtocolMethod(L"Runtime.evaluate",
        LR"({"expression":"document.title","returnByValue":true,"silent":true,"userGesture":false})", handler);
}
