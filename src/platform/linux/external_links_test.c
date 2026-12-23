/* External links in the GTK host: the list native_sdk_gtk_set_security_policy
 * stores, matched as the navigation and new-window handlers match it
 * before handing a URL to the system. gtk_host.c is compiled into this
 * harness, which checks, with nothing launched and no display,
 *
 *  - "*" allows http and https URLs, and no custom scheme, mailto:, file:,
 *    javascript:, data: or blob: URL;
 *  - "mailto:*" and exact entries open the schemes they name;
 *  - an exact http(s) entry still allows the other URLs of its origin, an
 *    exact entry of another scheme only itself;
 *  - a link for another app (mailto:, tel:) is "<scheme>://local", never
 *    the app's own zero://inline, so the default allowed_origins do not
 *    keep it from external_links; data:, blob: and about: stay inline;
 *  - the "deny" action keeps the list from being consulted at all (the
 *    handlers test external_link_action first; this checks it is stored).
 *
 * Exit status 0 means every check passed. */
#include "gtk_host.c"

static int failures;
static int checks;

typedef struct {
    const char *url;
    int allowed;
} ListCase;

/* external_links ["*", "mailto:*", "zoommtg://zoom.us"]. */
static const ListCase wildcard_list[] = {
    { "http://example.com/", 1 },
    { "https://example.com/docs?q=1", 1 },
    { "zoommtg://zoom.us/join?confno=1", 0 },
    { "zoommtg://zoom.us", 1 },
    { "smb://server/share", 0 },
    { "ms-settings:privacy", 0 },
    { "mailto:someone@example.com", 1 },
    { "tel:+15550100", 0 },
    { "file:///etc/passwd", 0 },
    { "javascript:alert(1)", 0 },
    { "data:text/html,<p>x</p>", 0 },
    { "blob:https://own.example/0b7c6e4e", 0 },
    { "about:blank", 0 },
    { "zero://app/index.html", 0 },
};

/* external_links ["https://exact.example", "zoommtg://zoom.us"]. */
static const ListCase exact_list[] = {
    { "https://exact.example", 1 },
    { "https://exact.example/page", 1 },
    { "https://other.example/", 0 },
    { "zoommtg://zoom.us", 1 },
    { "zoommtg://zoom.us/join", 0 },
};

static void check_list(native_sdk_gtk_host_t *host, const char *external, const ListCase *cases, size_t count) {
    const char origins[] = "zero://inline\nhttps://own.example";
    native_sdk_gtk_set_security_policy(host, origins, sizeof(origins) - 1, external, strlen(external), 1);
    checks++;
    if (host->external_link_action != 1) {
        failures++;
        fprintf(stderr, "FAIL: the open_system_browser action is stored\n");
    }
    for (size_t i = 0; i < count; i++) {
        checks++;
        const int allowed = native_sdk_external_list_matches(host->allowed_external_urls, host->allowed_external_urls_count, cases[i].url) != 0;
        if (allowed != cases[i].allowed) {
            failures++;
            fprintf(stderr, "FAIL: external_links \"%s\" %s %s\n", external, cases[i].allowed ? "should allow" : "should not allow", cases[i].url);
        }
    }
}

typedef struct {
    const char *url;
    const char *origin;
} OriginCase;

static const OriginCase origins[] = {
    { "mailto:someone@example.com", "mailto://local" },
    { "MAILTO:someone@example.com", "mailto://local" },
    { "tel:+15550100", "tel://local" },
    { "x-app.v2+beta:open", "x-app.v2+beta://local" },
    { "data:text/plain,x", "zero://inline" },
    { "blob:null/0b7c6e4e", "zero://inline" },
    { "about:blank", "zero://inline" },
    { "ABOUT:blank", "zero://inline" },
    { "", "zero://inline" },
    { "https://own.example/page", "https://own.example" },
};

static void check_origins(native_sdk_gtk_host_t *host) {
    const char allowed[] = "zero://inline\nhttps://own.example";
    native_sdk_gtk_set_security_policy(host, allowed, sizeof(allowed) - 1, "", 0, 0);
    for (size_t i = 0; i < sizeof(origins) / sizeof(origins[0]); i++) {
        checks++;
        char *origin = native_sdk_origin_for_uri(origins[i].url);
        if (strcmp(origin, origins[i].origin) != 0) {
            failures++;
            fprintf(stderr, "FAIL: origin of \"%s\" is %s, not %s\n", origins[i].url, origin, origins[i].origin);
        }
        g_free(origin);
    }
    checks++;
    if (native_sdk_policy_list_matches(host->allowed_origins, host->allowed_origins_count, "mailto:someone@example.com")) {
        failures++;
        fprintf(stderr, "FAIL: the app's own origins cover a mailto: link\n");
    }
    checks++;
    if (!native_sdk_policy_list_matches(host->allowed_origins, host->allowed_origins_count, "data:text/plain,x")) {
        failures++;
        fprintf(stderr, "FAIL: data: is no longer inline content\n");
    }
}

int main(void) {
    native_sdk_gtk_host_t *host = calloc(1, sizeof(*host));
    if (!host) return 1;
    check_list(host, "*\nmailto:*\nzoommtg://zoom.us", wildcard_list, sizeof(wildcard_list) / sizeof(wildcard_list[0]));
    check_list(host, "https://exact.example\nzoommtg://zoom.us", exact_list, sizeof(exact_list) / sizeof(exact_list[0]));
    const char *origins_for_browser[] = { "*" };
    const native_sdk_webview_policy_t browser = { "browser", origins_for_browser, 1, {0} };
    native_sdk_gtk_set_webview_security(host, &browser, 1);
    const ListCase child_links[] = {
        { "https://other.example/docs", 1 }, { "blob:null/abcd", 1 },
        { "data:text/html,page", 1 }, { "about:blank", 1 },
        { "mailto:someone@example.com", 0 }, { "zero://app", 0 }, { "file:///etc/hosts", 0 },
    };
    for (size_t i = 0; i < sizeof(child_links) / sizeof(child_links[0]); ++i) {
        checks++;
        if (native_sdk_allows_view_url(host, "browser", child_links[i].url) != child_links[i].allowed) {
            failures++;
            fprintf(stderr, "FAIL: child navigation policy for %s\n", child_links[i].url);
        }
    }
    checks++;
    if (native_sdk_allows_view_url(host, "main", "https://other.example/docs") ||
        native_sdk_allows_view_url(host, "Browser", "https://other.example/docs")) {
        failures++;
        fprintf(stderr, "FAIL: child policy applied to another label\n");
    }
    check_origins(host);
    checks++;
    if (native_sdk_external_list_matches(host->allowed_external_urls, host->allowed_external_urls_count, NULL)) {
        failures++;
        fprintf(stderr, "FAIL: a missing URL matches nothing\n");
    }
    native_sdk_gtk_set_security_policy(host, "", 0, "*", 1, 0);
    checks++;
    if (host->external_link_action != 0) {
        failures++;
        fprintf(stderr, "FAIL: the deny action is stored\n");
    }
    native_sdk_gtk_set_security_policy(host, "", 0, "", 0, 0);
    free(host);
    if (failures) {
        fprintf(stderr, "%d of %d checks failed\n", failures, checks);
        return 1;
    }
    printf("PASS: %d GTK host external-link checks\n", checks);
    return 0;
}
