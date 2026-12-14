/* Activation tokens against the production GTK host: gtk_host.c is
 * compiled into this harness, which drives real windows on an X11
 * display with a stand-in for single_instance.zig's token source, and
 * checks that
 *
 *  - a passive show (a window that shows without activating) never
 *    takes the token, so the launch's token stays for a present;
 *  - showing a hidden window and focusing or showing a visible one each
 *    take the token once and hand it to GDK, which names it on the
 *    window (_NET_STARTUP_ID), puts an X11 id's input time on it
 *    (_NET_WM_USER_TIME) and ends the launch with a startup "remove" on
 *    the root window;
 *  - a present without a token, or with no token source at all, leaves
 *    the window's startup id alone and broadcasts nothing.
 *
 * Expiry and the single take live in single_instance.zig and are tested
 * there (zig build test-single-instance). Run this under an X11 server
 * (xvfb-run); no window manager is needed. Exit status 0 means every
 * check passed. */
#include "gtk_host.c"

#include <gdk/x11/gdkx.h>
#include <X11/Xatom.h>

static native_sdk_gtk_host_t *test_host;
static int failures;
static int checks;
static uint64_t next_window_id = 100;

#define CHECK(condition, ...)                                                   \
    do {                                                                        \
        checks++;                                                               \
        if (!(condition)) {                                                     \
            failures++;                                                         \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);                 \
            fprintf(stderr, __VA_ARGS__);                                       \
            fprintf(stderr, "\n");                                              \
        }                                                                       \
    } while (0)

/* ------------------------------------------------------------------------
 * The token source: one pending token, consumed by the take, like
 * single_instance.takeHostActivationToken. */

static const char *pending_token;
static int takes;

static size_t take_token(uint8_t *out, size_t capacity) {
    takes++;
    const char *token = pending_token;
    pending_token = NULL;
    if (!token) return 0;
    const size_t len = strlen(token);
    if (len == 0 || len >= capacity) return 0;
    memcpy(out, token, len + 1);
    return len;
}

/* ------------------------------------------------------------------------
 * Loop, window and X11 helpers. */

static gboolean pump_wake(gpointer data) {
    *(int *)data = 1;
    return G_SOURCE_REMOVE;
}

static void pump(int ms) {
    int done = 0;
    g_timeout_add((guint)ms, pump_wake, &done);
    while (!done) g_main_context_iteration(NULL, TRUE);
}

static native_sdk_gtk_window_t *window_of(uint64_t id) {
    return native_sdk_find_window(test_host, id);
}

static int is_mapped(uint64_t id) {
    native_sdk_gtk_window_t *win = window_of(id);
    return win && gtk_widget_get_mapped(GTK_WIDGET(win->gtk_window));
}

static int wait_mapped(uint64_t id, int timeout_ms) {
    for (int waited = 0; waited < timeout_ms; waited += 10) {
        if (is_mapped(id)) return 1;
        pump(10);
    }
    return is_mapped(id);
}

/* show_policy: 0 presents at creation, 2 creates hidden. */
static uint64_t create_window(int show_policy, int passive) {
    const uint64_t id = next_window_id++;
    char label[32];
    snprintf(label, sizeof(label), "w%llu", (unsigned long long)id);
    const uint32_t flags = passive ? 1u << 3 : 0;
    const int created = native_sdk_gtk_create_window(test_host, id, "token", strlen("token"), label, strlen(label),
                                                     0, 0, 320, 200, 1, 0, 0, 1, 1, 0, 0, show_policy, flags);
    CHECK(created, "create window %llu", (unsigned long long)id);
    return created ? id : 0;
}

static Display *gdk_xdisplay(void) {
    return gdk_x11_display_get_xdisplay(gdk_display_get_default());
}

static Window xid_of(uint64_t id) {
    native_sdk_gtk_window_t *win = window_of(id);
    GdkSurface *surface = win ? gtk_native_get_surface(GTK_NATIVE(win->gtk_window)) : NULL;
    return surface ? gdk_x11_surface_get_xid(surface) : None;
}

/* The window's _NET_STARTUP_ID into out ("" when unset). The read is a
 * round trip on GDK's own connection, after everything GDK sent. */
static void startup_id_of(uint64_t id, char *out, size_t capacity) {
    out[0] = 0;
    const Window xid = xid_of(id);
    if (xid == None) return;
    Display *display = gdk_xdisplay();
    Atom type;
    int format;
    unsigned long count, after;
    unsigned char *data = NULL;
    const Atom property = XInternAtom(display, "_NET_STARTUP_ID", False);
    if (XGetWindowProperty(display, xid, property, 0, 1024, False, AnyPropertyType, &type, &format, &count, &after, &data) == Success && data) {
        snprintf(out, capacity, "%.*s", (int)count, (const char *)data);
    }
    if (data) XFree(data);
}

static unsigned long cardinal_of(Display *display, Window window, Atom property, Atom kind) {
    Atom type;
    int format;
    unsigned long count, after, value = 0;
    unsigned char *data = NULL;
    if (XGetWindowProperty(display, window, property, 0, 1, False, kind, &type, &format, &count, &after, &data) == Success && data && count == 1) {
        value = *(unsigned long *)data;
    }
    if (data) XFree(data);
    return value;
}

/* The window's _NET_WM_USER_TIME; 0 when unset. GDK writes it on the
 * toplevel, or on the window _NET_WM_USER_TIME_WINDOW names when the
 * window manager advertises that hint. An X11 window manager compares
 * this time with the user's last input elsewhere when the window asks
 * to be raised. */
static unsigned long user_time_of(uint64_t id) {
    const Window toplevel = xid_of(id);
    if (toplevel == None) return 0;
    Display *display = gdk_xdisplay();
    const Atom user_time = XInternAtom(display, "_NET_WM_USER_TIME", False);
    const unsigned long own = cardinal_of(display, toplevel, user_time, XA_CARDINAL);
    if (own) return own;
    const Window time_window = (Window)cardinal_of(display, toplevel, XInternAtom(display, "_NET_WM_USER_TIME_WINDOW", False), XA_WINDOW);
    return time_window ? cardinal_of(display, time_window, user_time, XA_CARDINAL) : 0;
}

/* Startup-notification messages on the root window, read on a second
 * connection the way a window manager or launcher sees them. */
static Display *monitor;
static Atom info_begin;
static Atom info_more;
static char messages[8192];
static size_t messages_len;

static void monitor_open(void) {
    monitor = XOpenDisplay(NULL);
    if (!monitor) return;
    info_begin = XInternAtom(monitor, "_NET_STARTUP_INFO_BEGIN", False);
    info_more = XInternAtom(monitor, "_NET_STARTUP_INFO", False);
    XSelectInput(monitor, DefaultRootWindow(monitor), PropertyChangeMask);
    XSync(monitor, False);
}

/* Appends every complete message since the last drain to `messages`, one
 * per line, and returns how many arrived. */
static int monitor_drain(void) {
    if (!monitor) return 0;
    XSync(gdk_xdisplay(), False);
    XSync(monitor, False);
    static char partial[4096];
    static size_t partial_len;
    int complete = 0;
    while (XPending(monitor)) {
        XEvent event;
        XNextEvent(monitor, &event);
        if (event.type != ClientMessage) continue;
        if (event.xclient.message_type == info_begin) partial_len = 0;
        else if (event.xclient.message_type != info_more) continue;
        for (int i = 0; i < 20; i++) {
            const char c = event.xclient.data.b[i];
            if (c == 0) {
                if (messages_len + partial_len + 2 < sizeof(messages)) {
                    memcpy(messages + messages_len, partial, partial_len);
                    messages_len += partial_len;
                    messages[messages_len++] = '\n';
                    messages[messages_len] = 0;
                }
                partial_len = 0;
                complete++;
                break;
            }
            if (partial_len < sizeof(partial) - 1) partial[partial_len++] = c;
        }
    }
    return complete;
}

static void monitor_reset(void) {
    monitor_drain();
    messages_len = 0;
    messages[0] = 0;
}

/* Whether a startup "remove" naming `token` arrived since the last reset. */
static int removed(const char *token) {
    char quoted[256], plain[256];
    snprintf(quoted, sizeof(quoted), "remove: ID=\"%s\"", token);
    snprintf(plain, sizeof(plain), "remove: ID=%s", token);
    return strstr(messages, quoted) != NULL || strstr(messages, plain) != NULL;
}

/* ------------------------------------------------------------------------
 * Cases. */

static void case_passive_show_keeps_the_token(void) {
    const uint64_t id = create_window(2, 1);
    if (!id) return;
    pump(100);
    monitor_reset();
    pending_token = "passive-launch";
    takes = 0;
    CHECK(native_sdk_gtk_show_window(test_host, id), "show the passive window");
    CHECK(takes == 0, "a passive show took the token (%d takes)", takes);
    CHECK(pending_token != NULL, "a passive show consumed the token");
    CHECK(wait_mapped(id, 3000), "the passive window maps");
    char startup_id[256];
    startup_id_of(id, startup_id, sizeof(startup_id));
    CHECK(strcmp(startup_id, "passive-launch") != 0, "the passive window was named by the launch's token");
    monitor_drain();
    CHECK(!removed("passive-launch"), "a passive show ended the launch");
    pending_token = NULL;
}

static void case_hidden_show_takes_the_token(void) {
    const uint64_t id = create_window(2, 0);
    if (!id) return;
    pump(100);
    monitor_reset();
    pending_token = "hidden-launch";
    takes = 0;
    CHECK(native_sdk_gtk_show_window(test_host, id), "show the hidden window");
    CHECK(takes == 1 && pending_token == NULL, "showing a hidden window takes the token once (%d takes)", takes);
    CHECK(wait_mapped(id, 3000), "the hidden window maps");
    pump(100);
    char startup_id[256];
    startup_id_of(id, startup_id, sizeof(startup_id));
    CHECK(strcmp(startup_id, "hidden-launch") == 0, "the shown window carries the launch's id (got \"%s\")", startup_id);
    monitor_drain();
    CHECK(removed("hidden-launch"), "showing the window ends the launch (messages: %s)", messages);
}

static void case_visible_present_takes_the_token(void) {
    const uint64_t id = create_window(0, 0);
    if (!id) return;
    CHECK(wait_mapped(id, 3000), "the visible window maps");
    pump(100);
    char startup_id[256];

    /* An X11 launcher's id carries its input time after _TIME; the raise
     * is judged by that time, which GDK must put on the window. */
    monitor_reset();
    pending_token = "focus-launch_TIME4242";
    takes = 0;
    CHECK(native_sdk_gtk_focus_window(test_host, id), "focus the visible window");
    CHECK(takes == 1 && pending_token == NULL, "focusing takes the token once (%d takes)", takes);
    pump(100);
    startup_id_of(id, startup_id, sizeof(startup_id));
    CHECK(strcmp(startup_id, "focus-launch_TIME4242") == 0, "focus names the window with the launch's id (got \"%s\")", startup_id);
    CHECK(user_time_of(id) == 4242, "focus carries the launch's input time (user time %lu)", user_time_of(id));
    monitor_drain();
    CHECK(removed("focus-launch_TIME4242"), "focus ends the launch (messages: %s)", messages);

    monitor_reset();
    pending_token = "show-launch";
    takes = 0;
    CHECK(native_sdk_gtk_show_window(test_host, id), "show the visible window");
    CHECK(takes == 1 && pending_token == NULL, "showing a visible window takes the token once (%d takes)", takes);
    pump(100);
    startup_id_of(id, startup_id, sizeof(startup_id));
    CHECK(strcmp(startup_id, "show-launch") == 0, "show names the window with the launch's id (got \"%s\")", startup_id);
    monitor_drain();
    CHECK(removed("show-launch"), "show ends the launch (messages: %s)", messages);

    /* No token pending: the present asks, gets nothing, and names no
     * launch. (GTK's own present then drops the window's
     * _NET_STARTUP_ID, so that property is no witness here.) */
    monitor_reset();
    takes = 0;
    CHECK(native_sdk_gtk_focus_window(test_host, id), "focus without a token");
    CHECK(takes == 1, "a present asks for a token (%d takes)", takes);
    pump(100);
    startup_id_of(id, startup_id, sizeof(startup_id));
    CHECK(strcmp(startup_id, "show-launch") == 0 || startup_id[0] == 0, "a present without a token named the window \"%s\"", startup_id);
    CHECK(monitor_drain() == 0, "a present without a token broadcast: %s", messages);

    /* No token source (an app without single_instance): nothing is asked. */
    native_sdk_gtk_set_activation_token_source(test_host, NULL);
    monitor_reset();
    pending_token = "unasked";
    takes = 0;
    CHECK(native_sdk_gtk_focus_window(test_host, id), "focus without a token source");
    CHECK(takes == 0 && pending_token != NULL, "a host without a token source asked for one");
    pump(100);
    CHECK(monitor_drain() == 0, "a present without a token source broadcast: %s", messages);
    pending_token = NULL;
    native_sdk_gtk_set_activation_token_source(test_host, take_token);
}

static gboolean run_cases(gpointer data) {
    (void)data;
    monitor_open();
    CHECK(monitor != NULL, "open a second X11 connection to watch startup notifications");
    case_passive_show_keeps_the_token();
    case_hidden_show_takes_the_token();
    case_visible_present_takes_the_token();
    if (monitor) XCloseDisplay(monitor);
    native_sdk_gtk_stop(test_host);
    return G_SOURCE_REMOVE;
}

static void on_event(void *context, const native_sdk_gtk_event_t *event) {
    (void)context;
    if (event->kind == NATIVE_SDK_GTK_EVENT_START) g_idle_add(run_cases, NULL);
}

int main(void) {
    if (!getenv("DISPLAY")) {
        fprintf(stderr, "activation token test: no DISPLAY - run it under an X11 server (xvfb-run)\n");
        return 1;
    }
    gdk_set_allowed_backends("x11");
    /* The main window stays hidden, so closing test windows never ends
     * the loop; run_cases stops it. */
    test_host = native_sdk_gtk_create("token-test", strlen("token-test"), "", 0,
                                      "dev.native_sdk.activation_token_test", strlen("dev.native_sdk.activation_token_test"),
                                      "", 0, "main", 4, 0, 0, 320, 200, 1, 2, 0, 1, 0, 0, 0, 2, 0);
    if (!test_host) {
        fprintf(stderr, "activation token test: host create failed\n");
        return 1;
    }
    native_sdk_gtk_set_activation_token_source(test_host, take_token);
    native_sdk_gtk_run(test_host, on_event, NULL);
    native_sdk_gtk_destroy(test_host);
    printf("activation token test: %d checks, %d failures\n", checks, failures);
    return failures == 0 ? 0 : 1;
}
