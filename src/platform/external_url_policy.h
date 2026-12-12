#ifndef NATIVE_SDK_EXTERNAL_URL_POLICY_H
#define NATIVE_SDK_EXTERNAL_URL_POLICY_H

#include <stddef.h>
#include <string.h>

/* One entry of security.navigation.external_links.allowed_urls, as every
 * host matches it against a URL a page navigates to or asks a new window
 * for. allowsExternalUrl in src/security/root.zig and the compiled
 * authorization in packages/core/src/authorization.ts apply the same rules
 * to the URLs app code opens, and the manifest validator accepts only
 * entries these rules give a meaning:
 *
 *  - "*" allows every http: and https: URL, and nothing else;
 *  - "scheme:*" allows every URL of that scheme, such as "mailto:*";
 *  - "http(s)://host/path*" allows the URLs that start with everything
 *    before the "*";
 *  - any other entry allows exactly that URL.
 *
 * "*" and "scheme:*" compare the URL's scheme without regard to ASCII case
 * (RFC 3986, section 3.1); exact and prefix entries compare bytes. Each
 * host adds one rule of its own for page links: an entry that is exactly
 * an http(s) URL's origin (https://example.com) allows that URL too. A
 * URL whose scheme is never an
 * external link (javascript:, data:, blob:, file:, about:, the app's own
 * zero:, and one-letter schemes, which are Windows drive letters) matches no
 * entry. */

/* The length of the URL's scheme, without its colon, or 0 when it has
 * none: a letter, then letters, digits, "+", "-" or ".", then ":". */
static inline size_t native_sdk_url_scheme_length(const char *url, size_t len) {
    if (!url || len == 0) return 0;
    char ch = url[0];
    if (!((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z'))) return 0;
    for (size_t i = 1; i < len; i++) {
        ch = url[i];
        if (ch == ':') return i;
        if (!((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '+' || ch == '-' || ch == '.')) return 0;
    }
    return 0;
}

/* Whether the scheme (scheme_len bytes) is `name`, given in lowercase. */
static inline int native_sdk_url_scheme_is(const char *scheme, size_t scheme_len, const char *name) {
    const size_t name_len = strlen(name);
    if (scheme_len != name_len) return 0;
    for (size_t i = 0; i < name_len; i++) {
        char ch = scheme[i];
        if (ch >= 'A' && ch <= 'Z') ch = (char)(ch - 'A' + 'a');
        if (ch != name[i]) return 0;
    }
    return 1;
}

static inline int native_sdk_url_is_web(const char *url, size_t len) {
    const size_t scheme_len = native_sdk_url_scheme_length(url, len);
    return native_sdk_url_scheme_is(url, scheme_len, "http") || native_sdk_url_scheme_is(url, scheme_len, "https");
}

static inline int native_sdk_url_never_external(const char *url, size_t len) {
    static const char *const schemes[] = { "javascript", "data", "blob", "file", "about", "zero" };
    const size_t scheme_len = native_sdk_url_scheme_length(url, len);
    /* A one-letter scheme is a Windows drive letter, which the shell opens
     * as a local path, like file:. */
    if (scheme_len == 1) return 1;
    for (size_t i = 0; i < sizeof(schemes) / sizeof(schemes[0]); i++) {
        if (native_sdk_url_scheme_is(url, scheme_len, schemes[i])) return 1;
    }
    return 0;
}

/* An "http(s)://host/path" prefix: a "/" follows a host of at least one
 * byte. */
static inline int native_sdk_external_url_prefix_valid(const char *prefix, size_t len) {
    size_t host_start = 0;
    if (len >= 8 && memcmp(prefix, "https://", 8) == 0) host_start = 8;
    else if (len >= 7 && memcmp(prefix, "http://", 7) == 0) host_start = 7;
    else return 0;
    for (size_t i = host_start; i < len; i++) {
        if (prefix[i] == '/') return i > host_start;
    }
    return 0;
}

static inline int native_sdk_external_url_entry_matches(const char *entry, size_t entry_len, const char *url, size_t url_len) {
    if (!entry || !url) return 0;
    if (native_sdk_url_never_external(url, url_len)) return 0;
    if (entry_len == 1 && entry[0] == '*') return native_sdk_url_is_web(url, url_len);
    if (entry_len == url_len && memcmp(entry, url, url_len) == 0) return 1;
    if (entry_len < 2 || entry[entry_len - 1] != '*') return 0;
    if (entry_len > 2 && entry[entry_len - 2] == ':' && native_sdk_url_scheme_length(entry, entry_len) == entry_len - 2) {
        const size_t scheme_len = native_sdk_url_scheme_length(url, url_len);
        if (scheme_len != entry_len - 2) return 0;
        for (size_t i = 0; i < scheme_len; i++) {
            char a = entry[i], b = url[i];
            if (a >= 'A' && a <= 'Z') a = (char)(a - 'A' + 'a');
            if (b >= 'A' && b <= 'Z') b = (char)(b - 'A' + 'a');
            if (a != b) return 0;
        }
        return 1;
    }
    const size_t prefix_len = entry_len - 1;
    return native_sdk_external_url_prefix_valid(entry, prefix_len) && url_len >= prefix_len && memcmp(entry, url, prefix_len) == 0;
}

#endif
