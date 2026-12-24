#pragma once

#include <map>
#include <string>
#include <string_view>

static bool webViewHeaderEquals(std::wstring_view value, std::wstring_view lower) {
    if (value.size() != lower.size()) return false;
    for (size_t i = 0; i < value.size(); ++i) {
        wchar_t ch = value[i];
        if (ch >= L'A' && ch <= L'Z') ch += L'a' - L'A';
        if (ch != lower[i]) return false;
    }
    return true;
}

// Return the suffix beginning at a direct member's value. CDP events have
// nested objects with the same keys (notably initiator.type and request
// headers). Skip quoted strings and never search outside this object.
static std::wstring_view webViewProtocolMember(std::wstring_view json, std::wstring_view key, bool header = false) {
    size_t i = json.find_first_not_of(L" \r\n\t");
    if (i == json.npos || json[i] != L'{') return {};
    int depth = 0;
    while ((i = json.find_first_of(L"{}[]\"", i)) != json.npos) {
        const wchar_t ch = json[i++];
        if (ch == L'{' || ch == L'[') ++depth;
        else if (ch == L'}' || ch == L']') {
            if (--depth == 0) break;
        } else {
            const size_t start = i;
            while (i < json.size() && json[i] != L'"') i += json[i] == L'\\' ? 2 : 1;
            if (i >= json.size()) break;
            const auto name = json.substr(start, i - start);
            ++i;
            if (depth != 1 || (header ? !webViewHeaderEquals(name, key) : name != key)) continue;
            size_t colon = json.find_first_not_of(L" \r\n\t", i);
            if (colon == json.npos || json[colon] != L':') continue;
            const size_t value = json.find_first_not_of(L" \r\n\t", colon + 1);
            if (value != json.npos) return json.substr(value);
        }
    }
    return {};
}

static bool webViewProtocolString(std::wstring_view json, std::wstring &value) {
    if (json.empty() || json.front() != L'"') return false;
    size_t i = 1;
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

static std::wstring webViewProtocolText(std::wstring_view json, std::wstring_view key) {
    std::wstring value;
    if (!webViewProtocolString(webViewProtocolMember(json, key), value)) value.clear();
    return value;
}

static bool webViewTitleValue(std::wstring_view json, std::wstring &title) {
    return webViewProtocolMember(json, L"exceptionDetails").empty() &&
        webViewProtocolString(webViewProtocolMember(webViewProtocolMember(json, L"result"), L"value"), title);
}

enum class WebViewDocumentResult { unknown, refused, attachment, no_content, cancelled, failed };

// Network events share a requestId. A WebView2 error page can have a
// completely different loaderId. Associate the request with the root
// frame by frameId, and check the failed URL separately on refusal.
struct WebViewNavigationEvidence {
    struct Document {
        std::wstring request_id;
        std::wstring error;
        WebViewDocumentResult response = WebViewDocumentResult::unknown;
        bool cancelled = false;
    };

    std::wstring target;
    std::map<std::wstring, Document> documents;
    std::wstring main_frame, error_loader;
    WebViewDocumentResult result = WebViewDocumentResult::unknown;

    static std::wstring_view withoutFragment(std::wstring_view url) {
        return url.substr(0, url.find(L'#'));
    }

    void begin(std::wstring_view url) {
        *this = {};
        target = withoutFragment(url);
    }

    void requestWillBeSent(std::wstring_view json) {
        if (webViewProtocolText(json, L"type") != L"Document") return;
        const auto frame = webViewProtocolText(json, L"frameId");
        if (frame.empty()) return;
        const auto request = webViewProtocolMember(json, L"request");
        if (target.empty() || withoutFragment(webViewProtocolText(request, L"url")) != target) return;
        const auto id = webViewProtocolText(json, L"requestId");
        // Do not substitute the error page's own request for the failed one.
        if (!id.empty()) documents[frame] = Document{id, {}};
    }

    Document *findRequest(std::wstring_view json) {
        if (documents.empty() || webViewProtocolText(json, L"type") != L"Document") return nullptr;
        const auto id = webViewProtocolText(json, L"requestId");
        for (auto &entry : documents)
            if (entry.second.request_id == id) return &entry.second;
        return nullptr;
    }

    void responseReceived(std::wstring_view json) {
        auto *doc = findRequest(json);
        if (!doc) return;
        const auto response = webViewProtocolMember(json, L"response");
        const auto status = webViewProtocolMember(response, L"status");
        if (status.substr(0, status.find_first_of(L",} \r\n\t")) == L"204") {
            doc->response = WebViewDocumentResult::no_content;
            return;
        }
        const auto headers = webViewProtocolMember(response, L"headers");
        std::wstring disposition;
        if (!webViewProtocolString(webViewProtocolMember(headers, L"content-disposition", true), disposition)) return;
        const auto start = disposition.find_first_not_of(L" \t");
        if (start == disposition.npos) return;
        const auto kind = std::wstring_view(disposition).substr(start, disposition.find_first_of(L"; \t", start) - start);
        if (webViewHeaderEquals(kind, L"attachment"))
            doc->response = WebViewDocumentResult::attachment;
    }

    void loadingFailed(std::wstring_view json) {
        auto *doc = findRequest(json);
        if (!doc) return;
        // Chromium may follow a transport failure with an abort for the
        // same request when cancelling an automatic retry.
        if (!doc->error.empty() && doc->error != L"net::ERR_ABORTED") return;
        doc->error = webViewProtocolText(json, L"errorText");
        doc->cancelled = doc->error == L"net::ERR_ABORTED" && webViewProtocolMember(json, L"canceled").substr(0, 4) == L"true";
    }

    const Document *mainDocument() const {
        const auto it = documents.find(main_frame);
        return it == documents.end() ? nullptr : &it->second;
    }

    void readFrameTree(std::wstring_view json) {
        result = WebViewDocumentResult::unknown;
        const auto frame = webViewProtocolMember(webViewProtocolMember(json, L"frameTree"), L"frame");
        if (!webViewProtocolMember(frame, L"parentId").empty()) return;
        main_frame = webViewProtocolText(frame, L"id");
        error_loader = webViewProtocolText(frame, L"loaderId");
        const auto *doc = mainDocument();
        if (!doc) return;
        if (doc->error == L"net::ERR_CONNECTION_REFUSED") {
            if (withoutFragment(webViewProtocolText(frame, L"unreachableUrl")) == target)
                result = WebViewDocumentResult::refused;
        } else if (!doc->error.empty() && doc->error != L"net::ERR_ABORTED") {
            result = WebViewDocumentResult::failed;
        } else if (doc->response != WebViewDocumentResult::unknown) {
            result = doc->response;
        } else if (doc->cancelled) {
            result = WebViewDocumentResult::cancelled;
        }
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
