/* The external-link rules every host applies (external_url_policy.h),
 * checked on their own with no host, WebView or display, so they run on
 * every platform:
 *
 *  - "*" allows http and https URLs and no other scheme: custom schemes,
 *    mailto:, file:, javascript:, data: and blob: stay closed;
 *  - "scheme:*" and exact entries open the schemes an app names, with
 *    scheme names compared without regard to case;
 *  - http(s) prefixes keep their host and path boundaries;
 *  - javascript:, data:, blob:, file:, about:, zero: and one-letter
 *    (drive letter) URLs match no entry, even one that names them.
 *
 * Exit status 0 means every check passed. */
#include "external_url_policy.h"
#include "webview_policy.h"

#include <stdio.h>
#include <string.h>

typedef struct {
    const char *entry;
    const char *url;
    int expected;
} Case;

static const Case cases[] = {
    /* "*" is the web, and only the web. */
    { "*", "http://example.com/", 1 },
    { "*", "https://example.com/docs?q=1#top", 1 },
    { "*", "HTTPS://EXAMPLE.COM/", 1 },
    { "*", "zoommtg://zoom.us/join?confno=1", 0 },
    { "*", "smb://server/share", 0 },
    { "*", "ms-settings:privacy", 0 },
    { "*", "mailto:someone@example.com", 0 },
    { "*", "tel:+15550100", 0 },
    { "*", "file:///C:/Windows/System32/calc.exe", 0 },
    { "*", "javascript:alert(1)", 0 },
    { "*", "data:text/html,<p>x</p>", 0 },
    { "*", "blob:https://example.com/0b7c6e4e", 0 },
    { "*", "about:blank", 0 },
    { "*", "zero://app/index.html", 0 },
    { "*", "", 0 },
    { "*", "*", 0 },
    { "*", "https", 0 },
    { "*", "//example.com/", 0 },
    { "*", "http+x://example.com/", 0 },
    { "*", "httpx://example.com/", 0 },
    /* Other schemes open when an entry names them. */
    { "mailto:*", "mailto:someone@example.com", 1 },
    { "mailto:*", "MAILTO:someone@example.com", 1 },
    { "MAILTO:*", "mailto:someone@example.com", 1 },
    { "mailto:*", "mailtox:someone@example.com", 0 },
    { "mailto:*", "mailt:someone@example.com", 0 },
    { "mailto:*", "mailto", 0 },
    { "mailto:*", "https://example.com/", 0 },
    { "zoommtg:*", "zoommtg://zoom.us/join?confno=1", 1 },
    { "x-app.v2+beta:*", "x-app.v2+beta:open", 1 },
    { "https:*", "https://example.com/", 1 },
    { "https:*", "http://example.com/", 0 },
    { "mailto:support@example.com", "mailto:support@example.com", 1 },
    { "mailto:support@example.com", "mailto:support@example.com?subject=x", 0 },
    { "zoommtg://zoom.us/join", "zoommtg://zoom.us/join", 1 },
    { "zoommtg://zoom.us/join", "zoommtg://zoom.us/join?confno=1", 0 },
    { "1mailto:*", "1mailto:x", 0 },
    { ":*", ":x", 0 },
    { "a:b:*", "a:b:c", 0 },
    /* http(s) prefixes keep host and path boundaries. */
    { "https://example.com/docs/*", "https://example.com/docs/intro", 1 },
    { "https://example.com/docs/*", "https://example.com/docs", 0 },
    { "https://example.com/*", "https://example.com.evil/docs", 0 },
    { "https://example.com*", "https://example.com.evil/docs", 0 },
    { "https:///*", "https:///docs", 0 },
    { "HTTPS://example.com/*", "HTTPS://example.com/docs", 0 },
    { "zoommtg://zoom.us/*", "zoommtg://zoom.us/join", 0 },
    { "https://example.com/docs", "https://example.com/docs", 1 },
    { "https://example.com/docs", "https://example.com/docs/", 0 },
    /* Never external, whatever the entry says. */
    { "javascript:*", "javascript:alert(1)", 0 },
    { "javascript:*", "JavaScript:alert(1)", 0 },
    { "javascript:alert(1)", "javascript:alert(1)", 0 },
    { "data:*", "data:text/plain,x", 0 },
    { "blob:*", "blob:https://example.com/0b7c6e4e", 0 },
    { "file:*", "file:///etc/passwd", 0 },
    { "file:///etc/passwd", "file:///etc/passwd", 0 },
    { "about:*", "about:blank", 0 },
    { "zero:*", "zero://app/index.html", 0 },
    { "c:*", "c:/Windows/notepad.exe", 0 },
    { "C:/Windows/notepad.exe", "C:/Windows/notepad.exe", 0 },
};

int main(void) {
    int failures = 0;
    const size_t count = sizeof(cases) / sizeof(cases[0]);
    for (size_t i = 0; i < count; i++) {
        const Case *test = &cases[i];
        const int actual = native_sdk_external_url_entry_matches(test->entry, strlen(test->entry), test->url, strlen(test->url)) != 0;
        if (actual != test->expected) {
            failures++;
            fprintf(stderr, "FAIL: entry \"%s\" %s \"%s\"\n", test->entry, test->expected ? "should allow" : "should not allow", test->url);
        }
    }
    /* A URL's bytes are compared up to its length, not a NUL. */
    if (native_sdk_external_url_entry_matches("mailto:*", 8, "mailto:a\0b", 10) != 1) {
        failures++;
        fprintf(stderr, "FAIL: an embedded NUL ends no URL\n");
    }
    if (native_sdk_external_url_entry_matches("*", 1, NULL, 0) != 0 || native_sdk_external_url_entry_matches(NULL, 0, "https://a/", 10) != 0) {
        failures++;
        fprintf(stderr, "FAIL: a missing entry or URL allows nothing\n");
    }
    const char *web[] = { "*" };
    const char *local[] = { "zero://app", "https://example.com/docs/*" };
    const native_sdk_webview_policy_t views[] = { { "browser", web, 1, {0} }, { "docs", local, 2, {0} } };
    const native_sdk_webview_policies_t policies = { views, 2 };
    if (native_sdk_webview_policy(policies, "main") || native_sdk_webview_policy(policies, "Browser") ||
        native_sdk_webview_policy(policies, "browser") != &views[0] ||
        native_sdk_webview_policy(policies, "docs") != &views[1] ||
        !native_sdk_webview_allows(&views[0], "HTTPS://other.example", NULL) ||
        !native_sdk_webview_allows(&views[0], "blob:null/id", NULL) ||
        !native_sdk_webview_allows(&views[0], "data:text/html,x", NULL) ||
        !native_sdk_webview_allows(&views[0], "about:blank", NULL) ||
        native_sdk_webview_allows(&views[0], "mailto:a@example.com", NULL) ||
        native_sdk_webview_allows(&views[0], "file:///tmp/x", "file://local") ||
        native_sdk_webview_allows(&views[0], "zero://app/index.html", "zero://app") ||
        !native_sdk_webview_allows(&views[1], "zero://app/index.html", "zero://app") ||
        !native_sdk_webview_allows(&views[1], "blob:https://example.com/id", "blob:https://example.com") ||
        !native_sdk_webview_allows(&views[1], "data:text/csv,a", "zero://inline") ||
        !native_sdk_webview_allows(&views[1], "about:srcdoc", "zero://inline") ||
        !native_sdk_webview_allows(&views[1], "https://example.com/docs/a", "https://example.com") ||
        native_sdk_webview_allows(&views[1], "https://example.com/docsmith", "https://example.com")) {
        failures++;
        fprintf(stderr, "FAIL: child WebView origin rules\n");
    }
    if (failures) return 1;
    printf("PASS: %zu external-link rule checks\n", count + 2);
    return 0;
}
