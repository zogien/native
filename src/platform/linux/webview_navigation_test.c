/* Drive the production child on a display with the WebKit sandbox enabled.
 * Reserve both loopback ports before listening so connection refusal and
 * recovery are real, including on the very first navigation. */
#include "gtk_host.c"
#include <libsoup/soup.h>

static native_sdk_gtk_host_t *host;
static WebKitWebView *view;
static SoupServer *server;
static GSocket *first, *second;
static char *home, *retry;
static int step, loading, starts, reason, downloaded, no_content, hanging, blocked, passed;
static char *current, *title, *failed;

static void check(int ok, const char *message) {
    if (ok) return;
    fprintf(stderr, "FAIL at step %d: %s\n", step, message);
    exit(1);
}

static GSocket *reserve_port(char **origin) {
    GSocket *socket = g_socket_new(G_SOCKET_FAMILY_IPV4, G_SOCKET_TYPE_STREAM, G_SOCKET_PROTOCOL_TCP, NULL);
    GInetAddress *ip = g_inet_address_new_loopback(G_SOCKET_FAMILY_IPV4);
    GSocketAddress *address = g_inet_socket_address_new(ip, 0);
    check(socket && g_socket_bind(socket, address, FALSE, NULL), "reserve port");
    g_object_unref(address);
    g_object_unref(ip);
    address = g_socket_get_local_address(socket, NULL);
    *origin = g_strdup_printf("http://127.0.0.1:%u", g_inet_socket_address_get_port(G_INET_SOCKET_ADDRESS(address)));
    g_object_unref(address);
    return socket;
}

static void serve(SoupServer *server, SoupServerMessage *message, const char *path, GHashTable *query, gpointer data) {
    (void)server;
    (void)query;
    (void)data;
    if (!strcmp(path, "/hang")) {
        hanging = 1;
        soup_server_message_pause(message);
        return;
    }
    if (!strcmp(path, "/204")) {
        no_content = 1;
        soup_server_message_set_status(message, SOUP_STATUS_NO_CONTENT, NULL);
        return;
    }
    if (!strcmp(path, "/file"))
        soup_message_headers_append(soup_server_message_get_response_headers(message), "Content-Disposition", "attachment; filename=test.txt");
    int missing = !strcmp(path, "/missing");
    const char *body = missing ? "<title>Missing</title>Site error" :
        !strcmp(path, "/slow") ? "<title>Slow</title><img src='/hang'>" :
        !strcmp(path, "/empty") ? "<p>Untitled</p>" :
        "<title>Ready</title><a id='download' href='/file'>Save</a>"
        "<a id='no-content' href='/204'>204</a><a id='blocked' href='https://blocked.invalid/'>Blocked</a>";
    soup_server_message_set_status(message, missing ? SOUP_STATUS_NOT_FOUND : SOUP_STATUS_OK, NULL);
    soup_server_message_set_response(message, "text/html", SOUP_MEMORY_COPY, body, strlen(body));
}

static void action(int value) {
    check(native_sdk_gtk_webview_action(host, 1, "page", 4, value), "child action");
}

static void script(const char *source) {
    webkit_web_view_evaluate_javascript(view, source, -1, NULL, NULL, NULL, NULL, NULL);
}

static gboolean observe_policy(WebKitWebView *wv, WebKitPolicyDecision *decision, WebKitPolicyDecisionType type, gpointer data) {
    (void)wv;
    (void)data;
    if (type == WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION &&
        !g_strcmp0(native_sdk_decision_uri(decision, type), "https://blocked.invalid/")) blocked = 1;
    return FALSE;
}

static void recover(GSocket *socket) {
    check(g_socket_listen(socket, NULL) && soup_server_listen_socket(server, socket, 0, NULL), "start server");
    starts = 0;
    action(NATIVE_SDK_RELOAD);
}

static gboolean advance(gpointer data) {
    (void)data;
    switch (step) {
        case 0:
        case 10:
            if (!reason || webkit_web_view_is_loading(view)) return G_SOURCE_CONTINUE;
            check(!loading && reason == NATIVE_SDK_WEBVIEW_ERROR_NETWORK, "connection refused");
            check(!strcmp(failed, step ? retry : home), "failed URL");
            check(step ? g_str_has_suffix(current, "/missing") && !strcmp(title, "Missing") :
                !*current && !*title, "preserved last committed state");
            recover(step ? second : first);
            break;
        case 1:
        case 11:
            if (!starts || loading || g_strcmp0(current, step == 1 ? home : retry) || g_strcmp0(title, "Ready"))
                return G_SOURCE_CONTINUE;
            check(!reason && !*failed, "retry cleared error");
            if (step == 11) {
                passed = 1;
                native_sdk_gtk_stop(host);
                return G_SOURCE_REMOVE;
            }
            action(NATIVE_SDK_STOP); // idle
            script("document.getElementById('download').click()");
            break;
        case 2:
            if (!downloaded || loading) return G_SOURCE_CONTINUE;
            check(!reason && !strcmp(current, home), "download");
            script("document.getElementById('no-content').click()");
            break;
        case 3:
            if (!no_content || loading) return G_SOURCE_CONTINUE;
            check(!reason && !strcmp(current, home), "204");
            script("document.getElementById('blocked').click()");
            break;
        case 4:
            if (!blocked || loading) return G_SOURCE_CONTINUE;
            check(!reason && !strcmp(current, home), "blocked navigation");
            script("document.title='Edited'");
            break;
        case 5:
            if (g_strcmp0(title, "Edited")) return G_SOURCE_CONTINUE;
            script("location.href='/empty'");
            break;
        case 6:
            if (loading || !g_str_has_suffix(current, "/empty")) return G_SOURCE_CONTINUE;
            check(!*title && !reason, "untitled");
            script("location.href='/slow'");
            break;
        case 7:
            if (!hanging || !g_str_has_suffix(current, "/slow") || strcmp(title, "Slow")) return G_SOURCE_CONTINUE;
            check(loading && !reason, "committed with outstanding resource");
            action(NATIVE_SDK_STOP);
            break;
        case 8:
            if (loading) return G_SOURCE_CONTINUE;
            check(!reason && g_str_has_suffix(current, "/slow") && !strcmp(title, "Slow"), "stop kept page");
            script("location.href='/missing'");
            break;
        case 9:
            if (loading || !g_str_has_suffix(current, "/missing") || strcmp(title, "Missing")) return G_SOURCE_CONTINUE;
            check(!reason, "site 404");
            webkit_web_view_load_uri(view, retry);
            break;
    }
    ++step;
    return G_SOURCE_CONTINUE;
}

static gboolean watchdog(gpointer data) {
    (void)data;
    check(0, "timed out");
    return G_SOURCE_REMOVE;
}

static void on_event(void *context, const native_sdk_gtk_event_t *event) {
    (void)context;
    if (event->kind == NATIVE_SDK_GTK_EVENT_START) {
        check(native_sdk_gtk_create_webview(host, 1, "page", 4, home, strlen(home), 0, 0, 400, 300, 1, 0, 0), "create");
        view = native_sdk_find_webview(native_sdk_find_window(host, 1), "page")->web_view;
        // Observe the request before the host consumes the decision.
        g_signal_handlers_disconnect_by_func(view, G_CALLBACK(on_decide_policy), native_sdk_find_window(host, 1));
        g_signal_connect(view, "decide-policy", G_CALLBACK(observe_policy), NULL);
        g_signal_connect(view, "decide-policy", G_CALLBACK(on_decide_policy), native_sdk_find_window(host, 1));
        g_timeout_add(50, advance, NULL);
    } else if (event->kind == NATIVE_SDK_GTK_EVENT_WEBVIEW_DOWNLOAD) {
        downloaded = 1;
    } else if (event->kind == NATIVE_SDK_GTK_EVENT_WEBVIEW_NAVIGATION) {
        check(event->window_id == 1 && !strcmp(event->view_label, "page"), "identity");
        g_free(current);
        g_free(title);
        g_free(failed);
        current = g_strndup(event->webview_url, event->webview_url_len);
        title = g_strndup(event->webview_title, event->webview_title_len);
        failed = g_strndup(event->webview_error_url, event->webview_error_url_len);
        loading = event->webview_loading;
        reason = event->webview_error_reason;
        if (loading) ++starts;
        fprintf(stderr, "step %d url=%s title=[%s] loading=%d error=%d %s\n", step, current, title, loading, reason, failed);
        check(!g_str_has_suffix(current, "/empty") || !*title, "old title at commit");
        check(!reason || step == 0 || step == 10, "unexpected failure");
    }
}

int main(void) {
    char *a, *b;
    first = reserve_port(&a);
    second = reserve_port(&b);
    home = g_strconcat(a, "/home", NULL);
    retry = g_strconcat(b, "/retry", NULL);
    const char *origins[] = {a, b};
    const native_sdk_webview_policy_t policy = {"page", origins, 2, {0}};
    server = soup_server_new(NULL, NULL);
    soup_server_add_handler(server, NULL, serve, NULL, NULL);
    const char app[] = "dev.native.navigation";
    host = native_sdk_gtk_create("navigation", 10, "Navigation", 10, app, strlen(app),
        "", 0, "main", 4, 0, 0, 640, 480, 0, 0, 0, 1, 0, 0, 0, 2, 0);
    check(host != NULL, "host");
    native_sdk_gtk_set_webview_security(host, &policy, 1);
    native_sdk_gtk_set_webview_policies(host, NATIVE_SDK_DOWNLOADS_DENY, 0, 0, 0, 0, 0, "", 0);
    g_timeout_add_seconds(60, watchdog, NULL);
    native_sdk_gtk_run(host, on_event, NULL);
    native_sdk_gtk_destroy(host);
    g_object_unref(server);
    g_object_unref(first);
    g_object_unref(second);
    g_free(home);
    g_free(retry);
    g_free(a);
    g_free(b);
    g_free(current);
    g_free(title);
    g_free(failed);
    check(passed, "all steps completed");
    puts("PASS: WebKitGTK child navigation");
    return 0;
}
