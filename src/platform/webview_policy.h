#ifndef NATIVE_SDK_WEBVIEW_POLICY_H
#define NATIVE_SDK_WEBVIEW_POLICY_H

#include "external_url_policy.h"

/* Wire values shared with platform.WebViewAction. */
enum { NATIVE_SDK_GO_BACK, NATIVE_SDK_GO_FORWARD, NATIVE_SDK_RELOAD, NATIVE_SDK_STOP };

/* platform.WebViewErrorReason; zero means the view has no load error. */
enum {
    NATIVE_SDK_WEBVIEW_ERROR_NETWORK = 1,
    NATIVE_SDK_WEBVIEW_ERROR_HOST_NOT_FOUND,
    NATIVE_SDK_WEBVIEW_ERROR_TIMEOUT,
    NATIVE_SDK_WEBVIEW_ERROR_CERTIFICATE,
    NATIVE_SDK_WEBVIEW_ERROR_OTHER,
};

/* Borrowed from policy_values.zig. The answers are already resolved in
 * camera, microphone, geolocation, notifications, clipboard_read order. */
typedef struct {
    const char *label;
    const char *const *origins;
    size_t count;
    int permissions[5];
} native_sdk_webview_policy_t;

typedef struct {
    const native_sdk_webview_policy_t *views;
    size_t count;
} native_sdk_webview_policies_t;

static inline const native_sdk_webview_policy_t *native_sdk_webview_policy(native_sdk_webview_policies_t policies, const char *label) {
    if (!label || !strcmp(label, "main")) return NULL;
    for (size_t i = 0; i < policies.count; ++i) {
        if (!strcmp(policies.views[i].label, label)) return &policies.views[i];
    }
    return NULL;
}

static inline int native_sdk_webview_http_url(const char *url) {
    if (!url) return 0;
    const size_t scheme = native_sdk_url_scheme_length(url, strlen(url));
    return native_sdk_url_scheme_is(url, scheme, "http") || native_sdk_url_scheme_is(url, scheme, "https");
}

/* Only for a listed child. Do not apply app-wide implicit grants (internal
 * assets) or the unrestricted app-wide wildcard here. */
static inline int native_sdk_webview_allows(const native_sdk_webview_policy_t *view, const char *url, const char *origin) {
    if (!url) return 0;
    const size_t scheme = native_sdk_url_scheme_length(url, strlen(url));
    if (!scheme) return 0;
    /* Pages make these URLs themselves (exports, embedded frames), so they
     * pass with any list. */
    if (native_sdk_url_scheme_is(url, scheme, "blob") || native_sdk_url_scheme_is(url, scheme, "data") ||
        native_sdk_url_scheme_is(url, scheme, "about")) return 1;
    for (size_t i = 0; i < view->count; ++i) {
        const char *entry = view->origins[i];
        if (!strcmp(entry, "*")) {
            if (native_sdk_url_scheme_is(url, scheme, "http") || native_sdk_url_scheme_is(url, scheme, "https")) return 1;
            continue;
        }
        if ((origin && !strcmp(entry, origin)) || !strcmp(entry, url)) return 1;
        const size_t len = strlen(entry);
        if (len && entry[len - 1] == '*' && native_sdk_external_url_prefix_valid(entry, len - 1) &&
            !strncmp(entry, url, len - 1)) return 1;
    }
    return 0;
}

#endif
