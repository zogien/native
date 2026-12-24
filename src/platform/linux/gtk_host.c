#include "gtk_host.h"
#include "alert_text.h"
#include "../dialog_buttons.h"
#include "../external_url_policy.h"
#include "../asset_range.h"
#include "../web_resource.h"
#include "gtk_pixels.h"

#include <gtk/gtk.h>
#include <glib/gstdio.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <math.h>
#include <stdint.h>
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <sys/wait.h>
#include <unistd.h>
#include "../webview_window_drag.h"
#include "../webview_launches.h"

/* NATIVE_SDK_ALLOW_WEBKITGTK_STUB is the build graph's declaration that
 * this app uses no web layer, and it wins over header visibility: on a
 * machine with the WebKitGTK development package installed, testing
 * __has_include first would compile the full embedded-web layer into a
 * native-only build and reintroduce the libwebkitgtk link its executable
 * must not carry (canvas apps are unaffected by the stub). Without the
 * define the header is required: every web-declaring build graph links
 * webkitgtk-6.0 (whose pkg-config flags provide the include path), so a
 * web build that cannot see it is misconfigured — fail it loudly instead
 * of shipping a host whose WebView loads report WebViewNotFound at
 * runtime. The same seam as the Windows host's
 * NATIVE_SDK_ALLOW_WEBVIEW2_STUB. */
#if defined(NATIVE_SDK_ALLOW_WEBKITGTK_STUB)
#define NATIVE_SDK_HAS_WEBKITGTK 0
/* Deliberately NO compiler diagnostic in this branch — not even an
 * informational #pragma message. The stub is the expected, configured
 * state of every native-only Linux build, and zig renders every clang
 * diagnostic of a failing translation unit as `error:` (its serialized
 * clang diagnostics carry no severity into the error bundle), so an
 * informational note here masquerades as the build-killing error the
 * moment any unrelated real error appears anywhere in this file. The
 * teaching lives where it is actionable instead: a stubbed host
 * reports WebViewNotFound the moment an app actually uses a WebView.
 *
 * The stubbed web layer keeps the window/webview bookkeeping SHAPE so
 * every GTK-only path (overlay reordering, focus lookups, window
 * teardown) compiles unchanged: the web-view pointers below are opaque
 * and permanently NULL — every path that could create one is compiled
 * out — so the NULL checks that already guard the lazy main WebView
 * also guard the compiled-out layer. These are LOCAL opaque types, not
 * WebKitGTK declarations: no header, no webkit_* symbol, and no
 * libwebkitgtk DT_NEEDED entry survives into the binary
 * (tools/audit_web_layer.zig pins that on the built executable). */
typedef struct native_sdk_absent_web_view WebKitWebView;
typedef struct native_sdk_absent_content_manager WebKitUserContentManager;
#elif __has_include(<webkit/webkit.h>)
#include <webkit/webkit.h>
#define NATIVE_SDK_HAS_WEBKITGTK 1
#else
#error "webkit/webkit.h not found: install the WebKitGTK 6.0 development package (libwebkitgtk-6.0-dev on Debian/Ubuntu), or define NATIVE_SDK_ALLOW_WEBKITGTK_STUB to build without the embedded web layer"
#endif

#define NATIVE_SDK_MAX_WINDOWS 16
#define NATIVE_SDK_MAX_WEBVIEWS 16
#define NATIVE_SDK_MAX_TIMERS 64
#define NATIVE_SDK_MAX_NATIVE_VIEWS 32
#define NATIVE_SDK_MAX_SHORTCUTS 64
#define NATIVE_SDK_MAX_MENU_ITEMS 128
/* Placement cache entries (native_sdk_gtk_placement_t): every open
 * window's plus the most recent closed ones'. */
#define NATIVE_SDK_MAX_PLACEMENTS 64

/* How long a window's default size must stay unchanged before its
 * placement settles. GTK has no end-of-resize event: an interactive
 * resize is a stream of configures, each of which updates the default
 * size, arriving far faster than this. */
#define NATIVE_SDK_PLACEMENT_SETTLE_MS 300

/* Tall hidden-titlebar band floor in logical pixels: the same 52 the
 * macOS host's unified-toolbar band settles at, so a toolbar-height app
 * header meets the same band across platforms. Applied as a size
 * REQUEST on the header bar — a theme that needs more keeps its own
 * height; nothing is ever clipped. */
#define NATIVE_SDK_GTK_TALL_TITLEBAR_PX 52

#define NATIVE_SDK_SHORTCUT_MODIFIER_PRIMARY (1u << 0)
#define NATIVE_SDK_SHORTCUT_MODIFIER_COMMAND (1u << 1)
#define NATIVE_SDK_SHORTCUT_MODIFIER_CONTROL (1u << 2)
#define NATIVE_SDK_SHORTCUT_MODIFIER_OPTION  (1u << 3)
#define NATIVE_SDK_SHORTCUT_MODIFIER_SHIFT   (1u << 4)

static size_t native_sdk_overflow_size(size_t buffer_len) {
    return buffer_len == SIZE_MAX ? SIZE_MAX : buffer_len + 1;
}

#define NATIVE_SDK_GTK_VIEW_WEBVIEW 0
#define NATIVE_SDK_GTK_VIEW_TOOLBAR 1
#define NATIVE_SDK_GTK_VIEW_TITLEBAR_ACCESSORY 2
#define NATIVE_SDK_GTK_VIEW_SIDEBAR 3
#define NATIVE_SDK_GTK_VIEW_STATUSBAR 4
#define NATIVE_SDK_GTK_VIEW_SPLIT 5
#define NATIVE_SDK_GTK_VIEW_STACK 6
#define NATIVE_SDK_GTK_VIEW_BUTTON 7
#define NATIVE_SDK_GTK_VIEW_TEXT_FIELD 8
#define NATIVE_SDK_GTK_VIEW_SEARCH_FIELD 9
#define NATIVE_SDK_GTK_VIEW_LABEL 10
#define NATIVE_SDK_GTK_VIEW_SPACER 11
#define NATIVE_SDK_GTK_VIEW_GPU_SURFACE 12
#define NATIVE_SDK_GTK_VIEW_CHECKBOX 13
#define NATIVE_SDK_GTK_VIEW_TOGGLE 14
#define NATIVE_SDK_GTK_VIEW_PROGRESS_INDICATOR 15
#define NATIVE_SDK_GTK_VIEW_SEGMENTED_CONTROL 16
#define NATIVE_SDK_GTK_VIEW_ICON_BUTTON 17
#define NATIVE_SDK_GTK_VIEW_LIST_ITEM 18

typedef struct native_sdk_gtk_shortcut {
    char *id;
    char *key;
    uint32_t modifiers;
} native_sdk_gtk_shortcut_t;

typedef struct native_sdk_gtk_menu_action {
    char *name;
    char *command;
    struct native_sdk_gtk_host *host;
} native_sdk_gtk_menu_action_t;

/* One presented context menu (GtkPopoverMenu): its GMenu dispatches
 * through a per-invocation GSimpleActionGroup inserted on the presenting
 * widget, so nothing ever lands in the application action map the menu
 * bar owns. Exactly one CONTEXT_MENU_ACTION event is emitted per
 * request: the selected item's action sets `emitted`, and the popover's
 * "closed" teardown idle emits the dismissal (item 0) only when no
 * selection did. `popover` and `parent` are weak pointers (GLib nulls
 * them if the widgets die first, e.g. the owning window closes while
 * the menu is up); `host->context_menu` tracks the single CURRENT
 * instance and `host->context_menu_teardowns` every state whose
 * teardown idle is queued, so destroy can cancel each pending source
 * before the captured pointers go stale. */
typedef struct native_sdk_gtk_context_menu {
    struct native_sdk_gtk_host *host;
    uint64_t window_id;
    char *view_label;
    uint64_t token;
    /* Per-invocation action-group namespace ("native-sdk-context-<serial>").
     * Popovers are asynchronous, so a re-click can install a successor
     * menu while this one's deferred teardown idle is still queued; a
     * shared namespace would let the stale teardown remove the action
     * group the SUCCESSOR just inserted on the same parent, leaving the
     * replacement menu inert. A unique name per request means teardown
     * can only ever remove its own group. */
    char group_name[48];
    GtkWidget *popover;
    GtkWidget *parent;
    int emitted;
    guint teardown_idle;
    /* Link in `host->context_menu_teardowns` while `teardown_idle` is
     * queued (threaded through the states themselves; no allocation). */
    struct native_sdk_gtk_context_menu *next_teardown;
} native_sdk_gtk_context_menu_t;

/* One rectangle of the runtime-pushed window-drag mirror (markup
 * `window-drag="true"`), in the owning gpu_surface view's logical
 * coordinates. Exclusions are the press-claiming widgets INSIDE a drag
 * region — a button in a drag header keeps its press. */
typedef struct native_sdk_gtk_drag_region {
    double x;
    double y;
    double width;
    double height;
    int exclusion;
} native_sdk_gtk_drag_region_t;

typedef struct native_sdk_gtk_webview {
    char *label;
    WebKitWebView *web_view;
    double x;
    double y;
    double width;
    double height;
    int layer;
    int transparent;
    int bridge_enabled;
    WebKitUserContentManager *content_manager;
    /* The URL the SDK last assigned (create or navigate): what a reload
     * after a web process exit loads again. */
    char *url;
    char *reported_uri;
    char *reported_title;
    char *failed_uri;
    int load_error;
    int loading;
    int tls_error;
    int provisional;
    /* 1 once a load failed, 2 while the error page WebKitGTK then loads
     * under the failed URL is starting or shown. It is no navigation. */
    int error_page;
} native_sdk_gtk_webview_t;

typedef struct native_sdk_gtk_native_view {
    char *label;
    char *parent;
    char *role;
    char *accessibility_label;
    char *text;
    char *command;
    GtkWidget *widget;
    struct native_sdk_gtk_window *window;
    double x;
    double y;
    double width;
    double height;
    int kind;
    int layer;
    int visible;
    int enabled;
    int explicit_text;
    gulong action_handler;
    /* gpu_surface (software canvas) state */
    unsigned char *gpu_argb;
    int gpu_buf_width;
    int gpu_buf_height;
    int gpu_buf_stride;
    /* Pre-first-present placeholder pump ONLY: a repeating timeout that
     * arms the scheduler below until the first present lands, then
     * removes itself (the macOS host's placeholder display timer, in
     * GLib terms). Steady state never ticks it. */
    guint gpu_frame_timer;
    /* ONE frame-event scheduler per surface (the macOS design): every
     * producer that wants a frame event — runtime frame requests, pixel
     * presents (the completion analog), the placeholder pump — funnels
     * through native_sdk_gpu_surface_schedule_frame_emission, which keeps
     * at most one emission in flight (gpu_emit_source is its GLib source)
     * and fires it on the frame-interval grid anchored at
     * gpu_last_emit_ns. Producers landing while one is queued fold into
     * it: their facts (nonblank, sample color, buffer contents) are
     * already view state when the emission fires. gpu_presented flips on
     * the first present and retires the placeholder pump — from then on
     * frames are demand-driven, so an idle surface emits ZERO frame
     * events (the idle law the macOS host enforces). */
    guint gpu_emit_source;
    uint64_t gpu_last_emit_ns;
    int gpu_presented;
    uint64_t gpu_frame_index;
    double gpu_emitted_width;
    double gpu_emitted_height;
    double gpu_emitted_scale;
    int gpu_nonblank;
    uint32_t gpu_sample_color;
    int gpu_pointer_down;
    double gpu_pointer_x;
    double gpu_pointer_y;
    GtkIMContext *gpu_im_context;
    char *gpu_preedit_text;
    /* Window-drag region mirror (see native_sdk_gtk_drag_region_t),
     * malloc'd on each runtime push and replaced wholesale. The press
     * gesture consults it BEFORE emitting pointer_down, so a drag-region
     * press becomes a system window move the widget pipeline never sees
     * — the GTK reading of the Win32 host answering WM_NCHITTEST with
     * HTCAPTION. gpu_drag_claimed_press remembers a claimed press so the
     * matching release is swallowed too (no orphaned pointer_up). */
    native_sdk_gtk_drag_region_t *drag_regions;
    size_t drag_region_count;
    /* Keys whose composition-consumed key_down was suppressed (see
     * native_sdk_gpu_key_pressed): the matching key_up is swallowed too,
     * so the runtime never sees an orphan release — the drag-region
     * claimed-press discipline, applied to composition keys. Tracked by
     * PHYSICAL KEYCODE, never keyval: releasing Shift before the key
     * changes the keyval between press and release (Shift+A records A,
     * the release reads a) while the keycode names the same key both
     * ways. Zero means an empty slot; bounded rollover, and an
     * overflowed press falls back to emitting its release (activation
     * paths ignore a release without its press, so the fallback is
     * hygiene, not correctness). */
    guint gpu_suppressed_keycodes[8];
    /* A plain (no converted commit) composition cancel was just emitted
     * and its resolving key's own key_down is being suppressed: the
     * runtime's cancel-to-commit grace armed by that cancel expects the
     * key_down as its disarm, so the suppression emits a synthetic
     * duplicate cancel instead — a no-op everywhere except the grace
     * probe it disarms. Cleared when a converted commit's text_input
     * follows the cancel (the text itself consumes the grace). */
    int gpu_cancel_disarm_pending;
    int gpu_drag_claimed_press;
} native_sdk_gtk_native_view_t;

typedef struct native_sdk_gtk_app_timer {
    uint64_t id;
    guint source;
    int repeats;
    struct native_sdk_gtk_host *host;
    int in_use;
} native_sdk_gtk_app_timer_t;

/* The app's single audio player (see the audio section further down for
 * the backend rationale). All fields are main-loop-thread state: the
 * pipeline's bus messages arrive through a bus signal watch, which is a
 * GSource on the default GLib main context — the same loop GTK runs —
 * so unlike the other desktop hosts no explicit cross-thread
 * marshalling is needed. The one worker, the cache-fill download
 * thread, touches only files, the network, and its own GCancellable. */
typedef struct native_sdk_gtk_audio {
    int active;
    int url_source;
    /* Preroll complete (the pipeline's first async-done): transport
     * calls apply directly; before this they queue as pending_play /
     * pending seek. */
    int ready;
    /* Transport intent (un-paused), the `playing` flag events carry. */
    int playing;
    /* The honest buffering mirror: true from a stream's load until the
     * pipeline actually reaches PLAYING, and across mid-stream refills. */
    int buffering;
    /* A queue refill is in progress (buffering < 100% seen): the
     * pipeline is held paused internally — transport intent unchanged —
     * until the 100% report, the canonical streaming discipline. */
    int refilling;
    int loaded_emitted;
    int pending_play;
    int has_pending_seek;
    uint64_t pending_seek_ms;
    uint64_t duration_ms;
    double volume;
    guint position_timer;
    /* When a verified cache entry is playing, its path: a right-sized
     * entry that then fails to play is corrupt and is deleted before
     * the FAILED report so it never fools the next lookup. */
    char *cache_entry_path;
    void *playbin; /* GstElement* */
    void *bus;     /* GstBus* */
    /* The playbin's audio-filter `spectrum` analyzer (one ref owned
     * here; the playbin holds its own). NULL whenever the analyzer
     * could not be built — playback never depends on it, the SPECTRUM
     * reports simply never flow. */
    void *spectrum; /* GstElement* */
    /* Sample rate learned from the analyzer's sink caps at the first
     * spectrum message; 0 until negotiated. Per-pipeline state: every
     * load builds a fresh playbin, so a track's rate never leaks into
     * the next. */
    int spectrum_rate;
    gulong bus_handlers[6];
    GCancellable *download_cancel;
} native_sdk_gtk_audio_t;

typedef struct native_sdk_gtk_window {
    int window_drag_regions;
    uint64_t id;
    GtkWindow *gtk_window;
    WebKitWebView *web_view;
    GtkWidget *root_box;
    GtkWidget *menu_bar;
    GtkWidget *stack_root;
    /* Client-side decoration state for the hidden titlebar styles: the
     * GtkHeaderBar installed as the window's titlebar and the two
     * GtkWindowControls packed at its ends (either may render empty,
     * depending on which side the user's gtk-decoration-layout puts the
     * buttons). NULL on .standard windows. */
    GtkWidget *header_bar;
    GtkWidget *window_controls_start;
    GtkWidget *window_controls_end;
    WebKitUserContentManager *content_manager;
    struct native_sdk_gtk_host *host;
    char *label;
    char *title;
    char *asset_root;
    char *asset_entry;
    char *asset_origin;
    char *bridge_origin;
    int spa_fallback;
    /* The main WebView's last loaded source and its kind (0 inline HTML,
     * 1 URL, 2 assets served from asset_origin/asset_entry), kept so a
     * reload after a web process exit loads the same declaration. */
    char *main_source;
    int main_source_kind;
    /* A main WebView load the sandbox check turned away
     * (native_sdk_web_sandbox_ready), kept so a reload checks again and
     * loads it: the source, its kind, and the asset fields as the runtime
     * passed them. */
    int has_blocked_load;
    char *blocked_source;
    size_t blocked_source_len;
    int blocked_source_kind;
    char *blocked_asset_root;
    char *blocked_asset_entry;
    char *blocked_asset_origin;
    int blocked_spa_fallback;
    /* The create-time origin, passed through: GTK 4 cannot place a
     * toplevel (the compositor owns positions), so frame events and the
     * placement cache carry back exactly what the window was created
     * with. */
    double x;
    double y;
    double emitted_width;
    double emitted_height;
    double emitted_scale;
    /* What the window's default size adds around the content (root_box)
     * in its normal state, measured once at create — see
     * native_sdk_window_measure_chrome. Every content <-> default size
     * conversion uses these, so create and the placement cache are exact
     * inverses. */
    int chrome_width;
    int chrome_height;
    /* The pending placement settle after a default-size change; 0 when
     * none (see native_sdk_gtk_placement_t). */
    guint placement_settle_source;
    int transparent;
    int always_on_top;
    int click_through;
    int activate_on_show;
    int show_on_first_present;
    int policy_hidden;
    int shown;
    /* Set by the first show and never cleared: from then on the runtime
     * has had the window's frame events, hidden or not. */
    int shown_once;
    /* One-second safety reveal for a canvas window whose first present
     * never arrives. Zero once cancelled/fired. */
    guint deferred_show_source;
    /* The window WebView's z-position among the overlay children. 0 is
     * the classic bottom-most main child; apps that layer native views
     * UNDER the WebView (or the WebView over a canvas) set it through
     * the same layer channel the child views use. */
    int main_webview_layer;
    /* Last pointer press on a gpu_surface view, in window coordinates —
     * what an interactive window move begins from. The device/time pair
     * comes from the originating event; a zero time means no press has
     * been recorded yet. */
    GdkDevice *last_press_device;
    guint32 last_press_time;
    int last_press_button;
    double last_press_x;
    double last_press_y;
    native_sdk_gtk_webview_t webviews[NATIVE_SDK_MAX_WEBVIEWS];
    int webview_count;
    native_sdk_gtk_native_view_t native_views[NATIVE_SDK_MAX_NATIVE_VIEWS];
    int native_view_count;
} native_sdk_gtk_window_t;

/* The one app action every notification click activates. Its string
 * target is "body:<token>" or "action:<token>": the token is the opaque
 * binding the platform layer keeps for the notification's commands
 * (notification_records.zig), so no command name reaches the shell, and
 * a click on a notification from an earlier run finds no binding. */
static const char native_sdk_notification_action_name[] = "native-sdk-notification-action";

/* One asynchronous dialog (native_sdk_gtk_request_dialog), from request
 * until poll takes its result. GTK holds it as the finish callback's
 * data; once native_sdk_gtk_destroy detaches it (host NULL) the callback
 * only frees it. */
typedef struct native_sdk_gtk_dialog {
    struct native_sdk_gtk_dialog *next;
    native_sdk_gtk_host_t *host;
    uint64_t id;
    uint64_t parent_window_id;
    int kind;
    int folders;
    GObject *dialog;
    native_sdk_dialog_buttons_t buttons;
    GCancellable *cancellable;
    int finished;
    uint64_t finish_serial;
    int outcome;
    int button;
    GPtrArray *paths;
} native_sdk_gtk_dialog_t;

/* One window's PLACEMENT, the answer to window_placement_fn: its
 * normal-state content size, its create-time origin, and whether it is
 * maximized. Kept per window id on the host, apart from the window
 * slots, so it outlives the window: the close event's save asks after
 * the GtkWindow is gone, and a slot can be reused by the next window.
 *
 * Units and sources:
 *  - Size: logical pixels, the CONTENT (root_box) size the window's
 *    frame events report. GTK's default size is the normal-state size
 *    the platform itself keeps for this — it follows the user's resizes
 *    and stays put while the window is maximized, fullscreen, tiled or
 *    minimized — so the content size is the default size minus the
 *    window's measured chrome, the exact inverse of create.
 *  - Origin: passed through from create. GTK 4 has no window positions
 *    (the compositor places toplevels and never reports where), so a
 *    persisted origin is carried back unchanged and never applied.
 *  - Maximized: gtk_window_is_maximized, which also covers a window
 *    minimized or fullscreened from maximized.
 *
 * Settle points (the only places the cached answer advances): creation;
 * a maximize or unmaximize (notify::maximized), at once; a default-size
 * change, once it has held for NATIVE_SDK_PLACEMENT_SETTLE_MS — GTK has
 * no end-of-resize event, so an interactive resize keeps answering the
 * pre-resize placement until its stream of configures stops; and a
 * close or quit, at once, which also folds in a still-pending change.
 * A settle that changed the answer emits a window frame event, since
 * the runtime persists on frame events. */
typedef struct {
    uint64_t id;
    double x;
    double y;
    double width;
    double height;
    int maximized;
} native_sdk_gtk_placement_t;

/* The manifest's webview.downloads and webview.permissions answers, as
 * native_sdk_gtk_set_webview_policies hands them over (the orders of
 * WebViewDownloads and WebViewPermissionPolicy), and the index of each
 * permission kind in native_sdk_gtk_host::webview_permissions. */
#define NATIVE_SDK_DOWNLOADS_ASK 0
#define NATIVE_SDK_DOWNLOADS_FOLDER 1
#define NATIVE_SDK_DOWNLOADS_DENY 2
#define NATIVE_SDK_PERMISSION_ASK 0
#define NATIVE_SDK_PERMISSION_ALLOW 1
#define NATIVE_SDK_PERMISSION_DENY 2
#define NATIVE_SDK_PERMISSION_CAMERA 0
#define NATIVE_SDK_PERMISSION_MICROPHONE 1
#define NATIVE_SDK_PERMISSION_GEOLOCATION 2
#define NATIVE_SDK_PERMISSION_NOTIFICATIONS 3
#define NATIVE_SDK_PERMISSION_CLIPBOARD_READ 4
/* Wire values shared with platform.WebViewDownloadState. */
#define NATIVE_SDK_DOWNLOAD_STARTED 0
#define NATIVE_SDK_DOWNLOAD_COMPLETED 1
#define NATIVE_SDK_DOWNLOAD_FAILED 2
#define NATIVE_SDK_DOWNLOAD_CANCELLED 3

struct native_sdk_gtk_host {
    GtkApplication *app;
    /* Display providers are global and the display retains them until
     * explicitly removed. Keep the transparent-window stylesheet once
     * per host, rather than registering one immortal provider for every
     * transparent window created over the process lifetime. */
    GdkDisplay *transparent_css_display;
    GtkCssProvider *transparent_css_provider;
    char *app_name;
    char *window_title;
    char *bundle_id;
    char *icon_path;
    char *window_label;
    double init_x, init_y, init_width, init_height;
    int restore_frame;
    int initial_placement;
    int restore_policy;
    /* Startup-window options applied when on_activate creates @w1 (the
     * window does not exist yet when the host is created). */
    int init_resizable;
    int init_titlebar_style;
    double init_min_width;
    double init_min_height;
    int init_show_policy;
    uint32_t init_window_flags;

    native_sdk_gtk_event_callback_t callback;
    void *callback_context;
    native_sdk_gtk_bridge_callback_t bridge_callback;
    void *bridge_context;
    /* Read on the GTK thread only; see native_sdk_apply_activation_token. */
    native_sdk_gtk_take_activation_token_t take_activation_token;

    native_sdk_gtk_window_t windows[NATIVE_SDK_MAX_WINDOWS];
    int window_count;
    /* See native_sdk_gtk_placement_t; oldest first. */
    native_sdk_gtk_placement_t placements[NATIVE_SDK_MAX_PLACEMENTS];
    int placement_count;
    /* App timers (runtime `startTimer`) on the GLib main loop. */
    native_sdk_gtk_app_timer_t timers[NATIVE_SDK_MAX_TIMERS];
    int did_shutdown;
    int app_active;
    guint frame_timer;
    /* The quit verb's queued stop turn (native_sdk_gtk_stop), tracked
     * like frame_timer so it can be coalesced while pending and
     * removed at destroy — a bare g_idle_add would leave a second stop
     * request (the shutdown handler's error path can make one) holding
     * a freed host after the loop quits. Zero while none is queued;
     * the idle clears it as its first act. */
    guint stop_idle_source;

    native_sdk_webview_policies_t webview_policies;
    char **allowed_origins;
    int allowed_origins_count;
    char **allowed_external_urls;
    int allowed_external_urls_count;
    int external_link_action;
    int scheme_registered;
    const native_sdk_resource_router_t *resources;
    /* A data-directory override's web profile folder
     * (native_sdk_gtk_set_web_profile). Every WebView of this host then
     * keeps its website data (data/) and caches (cache/) there, in a
     * network session created with the first WebView, instead of in
     * WebKit's default session. NULL keeps the default session. */
    char *web_profile_root;
#if NATIVE_SDK_HAS_WEBKITGTK
    WebKitNetworkSession *network_session;
    /* Whether WebKit's sandbox can start (native_sdk_web_sandbox_ready): a
     * NATIVE_SDK_SANDBOX_* value, bwrap's message when it cannot, whether
     * the explanation was given, the install it offered, and the
     * launch_failed reports still queued. */
    int web_sandbox_state;
    char *web_sandbox_error;
    gboolean web_sandbox_explained;
    struct native_sdk_sandbox_fix *web_sandbox_fix;
    GSList *web_sandbox_reports;
#endif
    /* The app's WebView settings (native_sdk_gtk_set_webview_features),
     * applied to every WebView as it is created: whether the build allows
     * inspection (WebKitGTK's developer extras, the Inspect Element menu
     * item and the Web Inspector), and whether the manifest turns page zoom
     * (Ctrl+Plus/Minus/0 and Ctrl+wheel) and swipe navigation on. */
    gboolean webview_inspection;
    gboolean webview_zoom;
    gboolean webview_swipe_navigation;
    /* What a page's download does and how its permission requests are
     * answered (native_sdk_gtk_set_webview_policies): a WebViewDownloads
     * value, a WebViewPermissionPolicy value per NATIVE_SDK_PERMISSION_*
     * index, and the app's name for the permission prompt. */
    int webview_downloads;
    int webview_permissions[5];
    char *webview_display_name;
    uint64_t next_download_id;
#if NATIVE_SDK_HAS_WEBKITGTK
    /* The network sessions whose downloads the host follows (one reference
     * each), and the downloads not yet ended (native_sdk_gtk_download_t). */
    GPtrArray *download_sessions;
    GPtrArray *downloads;
#endif
    native_sdk_gtk_shortcut_t shortcuts[NATIVE_SDK_MAX_SHORTCUTS];
    int shortcut_count;
    GMenuModel *menu_model;
    native_sdk_gtk_menu_action_t menu_actions[NATIVE_SDK_MAX_MENU_ITEMS];
    int menu_action_count;
    /* The one live context menu (menus are modal-per-pointer, so one at
     * a time); owned here between show and the teardown idle. A
     * superseded menu is no longer pointed to from here but stays alive
     * until its own teardown idle runs — tracked below so destroy can
     * still reach it. */
    native_sdk_gtk_context_menu_t *context_menu;
    /* Every menu state with a teardown idle queued (the "closed"
     * handler pushes, native_sdk_context_menu_free unlinks) — tracked
     * like stop_idle_source so destroy can g_source_remove each pending
     * receipt and free its captured state inline instead of letting the
     * idle fire into a freed host. Singly linked through the states. */
    native_sdk_gtk_context_menu_t *context_menu_teardowns;
    /* Feeds each context menu's per-invocation action-group name. */
    uint64_t context_menu_serial;
    /* Notification buttons carry only an unguessable, process-scoped
     * token across the exported GApplication action. The command stays
     * private to this host, so another session-bus client cannot supply
     * an arbitrary command name and notifications from an earlier app
     * execution cannot dispatch into this one. The id map invalidates a
     * superseded same-id notification's token before replacement. */
    native_sdk_gtk_audio_t audio;
    /* Asynchronous dialogs not yet polled, newest first; finished ones
     * are handed back in finish order. */
    native_sdk_gtk_dialog_t *dialogs;
    uint64_t dialog_finish_serial;
    /* The queued wake that hands finished dialogs to the runtime, tracked
     * like stop_idle_source: finishes coalesce into it, and destroy
     * removes it so it never fires into a freed host. */
    guint dialog_wake_source;
};

static void native_sdk_emit(native_sdk_gtk_host_t *host, native_sdk_gtk_event_t event);
#if NATIVE_SDK_HAS_WEBKITGTK
static const char *native_sdk_webview_identity(native_sdk_gtk_host_t *host, WebKitWebView *web_view, uint64_t *window_id);
static gboolean native_sdk_decide_response(WebKitPolicyDecision *decision);
static void native_sdk_end_view_downloads(native_sdk_gtk_host_t *host, uint64_t window_id, const char *label);
#endif
static void native_sdk_context_menu_free(native_sdk_gtk_context_menu_t *menu);
static gboolean native_sdk_nudge_chrome_requery(gpointer data);
static gboolean native_sdk_on_file_drop(GtkDropTarget *target, const GValue *value, double x, double y, gpointer data);
static GtkWindow *native_sdk_parent_window(native_sdk_gtk_host_t *host);
static void native_sdk_cancel_dialogs_for_window(native_sdk_gtk_host_t *host, uint64_t window_id);
static void native_sdk_detach_dialogs(native_sdk_gtk_host_t *host);
static const char *native_sdk_shortcut_key_for_keyval(guint keyval, char *buffer, size_t buffer_len, int *uses_implicit_shift);
static void native_sdk_audio_release(native_sdk_gtk_host_t *host, int cancel_download);

static char *native_sdk_strndup(const char *s, size_t len) {
    char *out = malloc(len + 1);
    if (!out) return NULL;
    memcpy(out, s, len);
    out[len] = '\0';
    return out;
}


static void native_sdk_free_string_list(char **list, int count) {
    if (!list) return;
    for (int i = 0; i < count; i++) free(list[i]);
    free(list);
}

static char **native_sdk_parse_newline_list(const char *bytes, size_t len, int *out_count) {
    *out_count = 0;
    if (!bytes || len == 0) return NULL;

    int capacity = 4;
    char **result = malloc(sizeof(char *) * (size_t)capacity);
    if (!result) return NULL;

    const char *start = bytes;
    const char *end = bytes + len;
    while (start < end) {
        const char *nl = memchr(start, '\n', (size_t)(end - start));
        size_t seg_len = nl ? (size_t)(nl - start) : (size_t)(end - start);
        while (seg_len > 0 && (start[0] == ' ' || start[0] == '\t')) { start++; seg_len--; }
        while (seg_len > 0 && (start[seg_len - 1] == ' ' || start[seg_len - 1] == '\t' || start[seg_len - 1] == '\r')) seg_len--;
        if (seg_len > 0) {
            if (*out_count >= capacity) {
                capacity *= 2;
                char **tmp = realloc(result, sizeof(char *) * (size_t)capacity);
                if (!tmp) { native_sdk_free_string_list(result, *out_count); *out_count = 0; return NULL; }
                result = tmp;
            }
            result[*out_count] = native_sdk_strndup(start, seg_len);
            (*out_count)++;
        }
        start = nl ? nl + 1 : end;
    }
    return result;
}

static void native_sdk_replace_string(char **dest, const char *bytes, size_t len) {
    free(*dest);
    *dest = bytes && len > 0 ? native_sdk_strndup(bytes, len) : NULL;
}

static void native_sdk_clear_shortcuts(native_sdk_gtk_host_t *host) {
    if (!host) return;
    for (int i = 0; i < host->shortcut_count; i++) {
        free(host->shortcuts[i].id);
        free(host->shortcuts[i].key);
        memset(&host->shortcuts[i], 0, sizeof(host->shortcuts[i]));
    }
    host->shortcut_count = 0;
}

static void native_sdk_clear_menu_actions(native_sdk_gtk_host_t *host) {
    if (!host) return;
    const char *empty_accels[] = { NULL };
    for (int i = 0; i < host->menu_action_count; i++) {
        native_sdk_gtk_menu_action_t *action = &host->menu_actions[i];
        if (action->name && host->app) {
            char *detailed = g_strdup_printf("app.%s", action->name);
            gtk_application_set_accels_for_action(host->app, detailed, empty_accels);
            g_free(detailed);
            g_action_map_remove_action(G_ACTION_MAP(host->app), action->name);
        }
        g_free(action->name);
        free(action->command);
        memset(action, 0, sizeof(*action));
    }
    host->menu_action_count = 0;
}

static void native_sdk_clear_blocked_load(native_sdk_gtk_window_t *win) {
    free(win->blocked_source);
    free(win->blocked_asset_root);
    free(win->blocked_asset_entry);
    free(win->blocked_asset_origin);
    win->has_blocked_load = 0;
    win->blocked_source = NULL;
    win->blocked_source_len = 0;
    win->blocked_source_kind = 0;
    win->blocked_asset_root = NULL;
    win->blocked_asset_entry = NULL;
    win->blocked_asset_origin = NULL;
    win->blocked_spa_fallback = 0;
}

static void native_sdk_clear_window_source(native_sdk_gtk_window_t *win) {
    free(win->asset_root);
    free(win->asset_entry);
    free(win->asset_origin);
    free(win->bridge_origin);
    free(win->main_source);
    win->asset_root = NULL;
    win->asset_entry = NULL;
    win->asset_origin = NULL;
    win->bridge_origin = NULL;
    win->main_source = NULL;
    win->main_source_kind = 0;
    win->spa_fallback = 0;
}

#if NATIVE_SDK_HAS_WEBKITGTK
static int native_sdk_strings_equal(const char *a, const char *b) {
    return a && b && strcmp(a, b) == 0;
}

static int native_sdk_window_uses_public_asset_origin(native_sdk_gtk_host_t *host, native_sdk_gtk_window_t *current, const char *origin) {
    if (!origin) return 0;
    for (int i = 0; i < host->window_count; i++) {
        native_sdk_gtk_window_t *win = &host->windows[i];
        if (win == current || !win->asset_root || !win->bridge_origin) continue;
        if (strcmp(win->bridge_origin, origin) == 0) return 1;
    }
    return 0;
}

static char *native_sdk_internal_asset_origin(uint64_t window_id) {
    char buffer[96];
    int len = snprintf(buffer, sizeof(buffer), "zero://native-sdk-window-%llu", (unsigned long long)window_id);
    if (len <= 0 || (size_t)len >= sizeof(buffer)) return NULL;
    return native_sdk_strndup(buffer, (size_t)len);
}

static int native_sdk_window_allows_asset_origin(native_sdk_gtk_window_t *win, const char *origin) {
    return native_sdk_strings_equal(win->asset_origin, origin) || native_sdk_strings_equal(win->bridge_origin, origin);
}

typedef WebKitWebView *(*native_sdk_request_get_web_view_fn)(WebKitURISchemeRequest *request);

static native_sdk_request_get_web_view_fn native_sdk_request_get_web_view(void) {
    static int resolved = 0;
    static native_sdk_request_get_web_view_fn get_web_view = NULL;
    if (!resolved) {
        get_web_view = (native_sdk_request_get_web_view_fn)dlsym(RTLD_DEFAULT, "webkit_uri_scheme_request_get_web_view");
        resolved = 1;
    }
    return get_web_view;
}

static int native_sdk_request_web_view_supported(void) {
    return native_sdk_request_get_web_view() != NULL;
}

static WebKitWebView *native_sdk_request_web_view(WebKitURISchemeRequest *request) {
    native_sdk_request_get_web_view_fn get_web_view = native_sdk_request_get_web_view();
    return get_web_view ? get_web_view(request) : NULL;
}

static native_sdk_gtk_window_t *native_sdk_window_for_web_view(native_sdk_gtk_host_t *host, WebKitWebView *web_view) {
    if (!web_view) return NULL;
    for (int i = 0; i < host->window_count; i++) {
        native_sdk_gtk_window_t *win = &host->windows[i];
        if (win->web_view == web_view) return win;
        for (int j = 0; j < win->webview_count; j++) {
            if (win->webviews[j].web_view == web_view) return win;
        }
    }
    return NULL;
}

static int native_sdk_valid_webview_frame(double x, double y, double width, double height) {
    return x >= 0 && y >= 0 && width > 0 && height > 0;
}

static int native_sdk_webview_extent(double value) {
    return value > 1 ? (int)(value + 0.5) : 1;
}

static int native_sdk_webview_coord(double value) {
    return value > 0 ? (int)(value + 0.5) : 0;
}

static void native_sdk_apply_webview_frame(native_sdk_gtk_webview_t *webview) {
    if (!webview || !webview->web_view) return;
    GtkWidget *widget = GTK_WIDGET(webview->web_view);
    gtk_widget_set_halign(widget, GTK_ALIGN_START);
    gtk_widget_set_valign(widget, GTK_ALIGN_START);
    gtk_widget_set_margin_start(widget, native_sdk_webview_coord(webview->x));
    gtk_widget_set_margin_top(widget, native_sdk_webview_coord(webview->y));
    gtk_widget_set_size_request(widget, native_sdk_webview_extent(webview->width), native_sdk_webview_extent(webview->height));
}
#endif /* NATIVE_SDK_HAS_WEBKITGTK */

static int native_sdk_valid_native_view_frame(double x, double y, double width, double height) {
    return x >= 0 && y >= 0 && width >= 0 && height >= 0;
}

/* String-parameter byte caps for the native-view calls, mirroring the
 * runtime's platform limits (types.zig: max_view_label_bytes 64,
 * max_view_role_bytes 64, max_view_accessibility_label_bytes 256,
 * max_view_text_bytes 1024, and the command-id cap 128). The runtime
 * validates the same bounds before ever calling in, so a length past
 * them at THIS boundary means the arguments were corrupted in transit —
 * a caller compiled with a broken C ABI hands over shifted stack slots
 * where a pointer poses as a length. Refuse loudly and name the field
 * instead of memcpy-ing from a garbage pointer and faulting. */
#define NATIVE_SDK_MAX_VIEW_LABEL_BYTES 64
#define NATIVE_SDK_MAX_VIEW_ROLE_BYTES 64
#define NATIVE_SDK_MAX_VIEW_ACCESSIBILITY_LABEL_BYTES 256
#define NATIVE_SDK_MAX_VIEW_TEXT_BYTES 1024
#define NATIVE_SDK_MAX_VIEW_COMMAND_BYTES 128

static int native_sdk_valid_native_view_string(const char *what, size_t len, size_t max_len) {
    if (len <= max_len) return 1;
    g_warning("native view %s length %zu exceeds the platform cap %zu; refusing the call - "
              "the runtime never sends this, so the arguments likely arrived corrupted "
              "(a miscompiled C-ABI boundary hands the host shifted stack slots)",
        what, len, max_len);
    return 0;
}

static int native_sdk_valid_native_view_strings(size_t label_len, size_t parent_len, size_t role_len, size_t accessibility_label_len, size_t text_len, size_t command_len) {
    return native_sdk_valid_native_view_string("label", label_len, NATIVE_SDK_MAX_VIEW_LABEL_BYTES) &&
        native_sdk_valid_native_view_string("parent", parent_len, NATIVE_SDK_MAX_VIEW_LABEL_BYTES) &&
        native_sdk_valid_native_view_string("role", role_len, NATIVE_SDK_MAX_VIEW_ROLE_BYTES) &&
        native_sdk_valid_native_view_string("accessibility_label", accessibility_label_len, NATIVE_SDK_MAX_VIEW_ACCESSIBILITY_LABEL_BYTES) &&
        native_sdk_valid_native_view_string("text", text_len, NATIVE_SDK_MAX_VIEW_TEXT_BYTES) &&
        native_sdk_valid_native_view_string("command", command_len, NATIVE_SDK_MAX_VIEW_COMMAND_BYTES);
}

static int native_sdk_native_extent(double value) {
    return value > 0 ? (int)(value + 0.5) : 0;
}

static int native_sdk_native_coord(double value) {
    return value > 0 ? (int)(value + 0.5) : 0;
}

static int native_sdk_is_native_container_kind(int kind) {
    return kind == NATIVE_SDK_GTK_VIEW_TOOLBAR ||
        kind == NATIVE_SDK_GTK_VIEW_TITLEBAR_ACCESSORY ||
        kind == NATIVE_SDK_GTK_VIEW_SIDEBAR ||
        kind == NATIVE_SDK_GTK_VIEW_STATUSBAR ||
        kind == NATIVE_SDK_GTK_VIEW_SPLIT ||
        kind == NATIVE_SDK_GTK_VIEW_STACK ||
        kind == NATIVE_SDK_GTK_VIEW_SPACER;
}

static int native_sdk_is_supported_native_view_kind(int kind) {
    return native_sdk_is_native_container_kind(kind) ||
        kind == NATIVE_SDK_GTK_VIEW_GPU_SURFACE ||
        kind == NATIVE_SDK_GTK_VIEW_BUTTON ||
        kind == NATIVE_SDK_GTK_VIEW_ICON_BUTTON ||
        kind == NATIVE_SDK_GTK_VIEW_LIST_ITEM ||
        kind == NATIVE_SDK_GTK_VIEW_CHECKBOX ||
        kind == NATIVE_SDK_GTK_VIEW_TOGGLE ||
        kind == NATIVE_SDK_GTK_VIEW_SEGMENTED_CONTROL ||
        kind == NATIVE_SDK_GTK_VIEW_TEXT_FIELD ||
        kind == NATIVE_SDK_GTK_VIEW_SEARCH_FIELD ||
        kind == NATIVE_SDK_GTK_VIEW_LABEL ||
        kind == NATIVE_SDK_GTK_VIEW_PROGRESS_INDICATOR;
}

static const char *native_sdk_native_display_text(native_sdk_gtk_native_view_t *view) {
    if (!view) return "";
    if (view->text && view->text[0]) return view->text;
    if (view->role && view->role[0]) return view->role;
    return view->label ? view->label : "";
}

static const char *native_sdk_native_accessibility_label(native_sdk_gtk_native_view_t *view) {
    if (!view) return "";
    if (view->accessibility_label && view->accessibility_label[0]) return view->accessibility_label;
    if (view->role && view->role[0]) return view->role;
    if (view->text && view->text[0]) return view->text;
    return view->label ? view->label : "";
}

static native_sdk_gtk_native_view_t *native_sdk_find_native_view(native_sdk_gtk_window_t *win, const char *label) {
    if (!win || !label) return NULL;
    for (int i = 0; i < NATIVE_SDK_MAX_NATIVE_VIEWS; i++) {
        if (win->native_views[i].label && strcmp(win->native_views[i].label, label) == 0) return &win->native_views[i];
    }
    return NULL;
}

static void native_sdk_configure_segmented_widget(GtkWidget *box, const char *text) {
    if (!GTK_IS_BOX(box)) return;
    GtkWidget *child = gtk_widget_get_first_child(box);
    while (child) {
        GtkWidget *next = gtk_widget_get_next_sibling(child);
        gtk_box_remove(GTK_BOX(box), child);
        child = next;
    }

    const char *source = text && text[0] ? text : "One|Two";
    const char *start = source;
    int count = 0;
    for (const char *cursor = source;; cursor++) {
        if (*cursor != '|' && *cursor != '\0') continue;
        size_t len = (size_t)(cursor - start);
        while (len > 0 && (*start == ' ' || *start == '\t')) {
            start++;
            len--;
        }
        while (len > 0 && (start[len - 1] == ' ' || start[len - 1] == '\t')) len--;
        if (len > 0) {
            char *segment = g_strndup(start, len);
            GtkWidget *button = gtk_toggle_button_new_with_label(segment);
            gtk_widget_add_css_class(button, "flat");
            if (count == 0) gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(button), TRUE);
            gtk_box_append(GTK_BOX(box), button);
            g_free(segment);
            count++;
        }
        if (*cursor == '\0') break;
        start = cursor + 1;
    }

    if (count == 0) {
        GtkWidget *button = gtk_toggle_button_new_with_label("Segment");
        gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(button), TRUE);
        gtk_box_append(GTK_BOX(box), button);
    }
}

static GtkWidget *native_sdk_make_native_widget(int kind, const char *label, const char *text) {
    const char *display_text = text && text[0] ? text : (label ? label : "");
    switch (kind) {
        case NATIVE_SDK_GTK_VIEW_TOOLBAR:
        case NATIVE_SDK_GTK_VIEW_TITLEBAR_ACCESSORY:
        case NATIVE_SDK_GTK_VIEW_SIDEBAR:
        case NATIVE_SDK_GTK_VIEW_STATUSBAR:
        case NATIVE_SDK_GTK_VIEW_SPLIT:
        case NATIVE_SDK_GTK_VIEW_STACK:
        case NATIVE_SDK_GTK_VIEW_SPACER:
            return gtk_fixed_new();
        case NATIVE_SDK_GTK_VIEW_BUTTON:
            return gtk_button_new_with_label(display_text[0] ? display_text : "Button");
        case NATIVE_SDK_GTK_VIEW_ICON_BUTTON: {
            GtkWidget *button = gtk_button_new_with_label(display_text[0] ? display_text : "...");
            gtk_widget_add_css_class(button, "flat");
            gtk_widget_add_css_class(button, "circular");
            return button;
        }
        case NATIVE_SDK_GTK_VIEW_LIST_ITEM: {
            GtkWidget *button = gtk_button_new_with_label(display_text[0] ? display_text : "Item");
            gtk_widget_add_css_class(button, "flat");
            gtk_widget_set_halign(button, GTK_ALIGN_FILL);
            GtkWidget *child = gtk_widget_get_first_child(button);
            if (GTK_IS_LABEL(child)) gtk_label_set_xalign(GTK_LABEL(child), 0.0f);
            return button;
        }
        case NATIVE_SDK_GTK_VIEW_CHECKBOX:
            return gtk_check_button_new_with_label(display_text[0] ? display_text : "Checkbox");
        case NATIVE_SDK_GTK_VIEW_TOGGLE:
            return gtk_toggle_button_new_with_label(display_text[0] ? display_text : "Toggle");
        case NATIVE_SDK_GTK_VIEW_SEGMENTED_CONTROL: {
            GtkWidget *box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
            gtk_widget_add_css_class(box, "linked");
            native_sdk_configure_segmented_widget(box, display_text[0] ? display_text : "One|Two");
            return box;
        }
        case NATIVE_SDK_GTK_VIEW_TEXT_FIELD: {
            GtkWidget *entry = gtk_entry_new();
            gtk_entry_set_placeholder_text(GTK_ENTRY(entry), display_text);
            return entry;
        }
        case NATIVE_SDK_GTK_VIEW_SEARCH_FIELD: {
            GtkWidget *entry = gtk_entry_new();
            gtk_entry_set_placeholder_text(GTK_ENTRY(entry), display_text[0] ? display_text : "Search");
            return entry;
        }
        case NATIVE_SDK_GTK_VIEW_LABEL: {
            GtkWidget *view = gtk_label_new(display_text);
            gtk_label_set_ellipsize(GTK_LABEL(view), PANGO_ELLIPSIZE_END);
            gtk_label_set_xalign(GTK_LABEL(view), 0.0f);
            return view;
        }
        case NATIVE_SDK_GTK_VIEW_PROGRESS_INDICATOR: {
            GtkWidget *spinner = gtk_spinner_new();
            gtk_spinner_start(GTK_SPINNER(spinner));
            return spinner;
        }
        case NATIVE_SDK_GTK_VIEW_GPU_SURFACE: {
            GtkWidget *area = gtk_drawing_area_new();
            gtk_widget_set_focusable(area, TRUE);
            return area;
        }
        default:
            return NULL;
    }
}

/* ---------------------------------------------------------------- gpu surface
 *
 * A gpu_surface view is a GtkDrawingArea driven by the CPU pixel path: the
 * runtime rasterizes canvas frames with the reference renderer and hands
 * RGBA8 buffers to native_sdk_gtk_present_gpu_surface_pixels, which converts
 * them into a premultiplied CAIRO_FORMAT_ARGB32 buffer and queues a redraw.
 * Frame events are DEMAND-DRIVEN through one scheduler per surface (the
 * macOS host's design): runtime frame requests and pixel presents each
 * arm a single grid-anchored emission, so an armed animation loop sees
 * one gpu_surface_frame per frame interval and an idle surface sees
 * none. Until the first present lands, a placeholder pump arms the same
 * scheduler every 16 ms (the runtime's install choreography rides the
 * first frame events), then removes itself. gpu_surface_resize rides
 * the drawing area's resize/scale signals, no longer a poll. Pointer,
 * scroll, and key input map onto the same gpu_surface_input kinds the
 * AppKit host emits.
 *
 * Text input flows through a GtkIMContext (gtk_im_multicontext_new, so ibus /
 * fcitx / GtkIMContextSimple all work): key presses are offered to the IM
 * context first, committed text becomes text_input events, and preedit
 * updates become ime_set_composition / ime_commit_composition /
 * ime_cancel_composition — the same kinds the AppKit host derives from
 * insertText / setMarkedText / unmarkText. Keys the IM context consumes are
 * still surfaced as key_down events with an empty text payload (mirroring
 * AppKit, whose key_down never carries text), so activation keys like space
 * and enter keep working without double-inserting text.
 */

#define NATIVE_SDK_GTK_GPU_FRAME_INTERVAL_NS 16666667ull

#define NATIVE_SDK_GTK_GPU_INPUT_POINTER_DOWN 0
#define NATIVE_SDK_GTK_GPU_INPUT_POINTER_UP 1
#define NATIVE_SDK_GTK_GPU_INPUT_POINTER_MOVE 2
#define NATIVE_SDK_GTK_GPU_INPUT_POINTER_DRAG 3
#define NATIVE_SDK_GTK_GPU_INPUT_SCROLL 4
#define NATIVE_SDK_GTK_GPU_INPUT_KEY_DOWN 5
#define NATIVE_SDK_GTK_GPU_INPUT_KEY_UP 6
#define NATIVE_SDK_GTK_GPU_INPUT_TEXT_INPUT 7
#define NATIVE_SDK_GTK_GPU_INPUT_IME_SET_COMPOSITION 8
#define NATIVE_SDK_GTK_GPU_INPUT_IME_COMMIT_COMPOSITION 9
#define NATIVE_SDK_GTK_GPU_INPUT_IME_CANCEL_COMPOSITION 10
#define NATIVE_SDK_GTK_GPU_INPUT_POINTER_CANCEL 11
#define NATIVE_SDK_GTK_GPU_INPUT_DETENTED_SCROLL 15

static uint64_t native_sdk_gpu_timestamp_ns(void) {
    return (uint64_t)g_get_monotonic_time() * 1000ull;
}

static uint32_t native_sdk_gpu_modifier_flags(GdkModifierType state) {
    uint32_t flags = 0;
    if (state & GDK_CONTROL_MASK) flags |= NATIVE_SDK_SHORTCUT_MODIFIER_PRIMARY | NATIVE_SDK_SHORTCUT_MODIFIER_CONTROL;
    if (state & GDK_ALT_MASK) flags |= NATIVE_SDK_SHORTCUT_MODIFIER_OPTION;
    if (state & GDK_SHIFT_MASK) flags |= NATIVE_SDK_SHORTCUT_MODIFIER_SHIFT;
    if ((state & GDK_META_MASK) || (state & GDK_SUPER_MASK)) flags |= NATIVE_SDK_SHORTCUT_MODIFIER_COMMAND;
    return flags;
}

static void native_sdk_emit_gpu_surface_input(native_sdk_gtk_native_view_t *view, int input_kind, double x, double y, int button, double delta_x, double delta_y, const char *key, const char *text, uint32_t modifiers) {
    if (!view || !view->window || !view->window->host || !view->label) return;
    native_sdk_emit(view->window->host, (native_sdk_gtk_event_t){
        .kind = NATIVE_SDK_GTK_EVENT_GPU_SURFACE_INPUT,
        .window_id = view->window->id,
        .view_label = view->label,
        .view_label_len = strlen(view->label),
        .x = x,
        .y = y,
        .timestamp_ns = native_sdk_gpu_timestamp_ns(),
        .input_kind = input_kind,
        .button = button,
        .delta_x = delta_x,
        .delta_y = delta_y,
        .key_text = key ? key : "",
        .key_text_len = key ? strlen(key) : 0,
        .input_text = text ? text : "",
        .input_text_len = text ? strlen(text) : 0,
        .shortcut_modifiers = modifiers,
    });
}

static void native_sdk_emit_gpu_surface_text_input(native_sdk_gtk_native_view_t *view, int input_kind, const char *text, int has_composition_cursor, size_t composition_cursor) {
    if (!view || !view->window || !view->window->host || !view->label) return;
    native_sdk_emit(view->window->host, (native_sdk_gtk_event_t){
        .kind = NATIVE_SDK_GTK_EVENT_GPU_SURFACE_INPUT,
        .window_id = view->window->id,
        .view_label = view->label,
        .view_label_len = strlen(view->label),
        .timestamp_ns = native_sdk_gpu_timestamp_ns(),
        .input_kind = input_kind,
        .key_text = "",
        .key_text_len = 0,
        .input_text = text ? text : "",
        .input_text_len = text ? strlen(text) : 0,
        .has_composition_cursor = has_composition_cursor,
        .composition_cursor = composition_cursor,
    });
}

static int native_sdk_gpu_surface_has_preedit(const native_sdk_gtk_native_view_t *view) {
    return view && view->gpu_preedit_text && view->gpu_preedit_text[0];
}

static void native_sdk_gpu_surface_clear_preedit(native_sdk_gtk_native_view_t *view) {
    if (!view) return;
    free(view->gpu_preedit_text);
    view->gpu_preedit_text = NULL;
}

/* IM context committed text. Mirrors AppKit's insertText: committing exactly
 * the marked text becomes ime_commit_composition; committing different text
 * while a composition is active cancels it first, then inserts. */
static void native_sdk_gpu_im_commit(GtkIMContext *context, const char *text, gpointer data) {
    (void)context;
    native_sdk_gtk_native_view_t *view = data;
    if (!view || !text || !text[0]) return;
    const int had_preedit = native_sdk_gpu_surface_has_preedit(view);
    if (had_preedit && strcmp(view->gpu_preedit_text, text) == 0) {
        native_sdk_gpu_surface_clear_preedit(view);
        native_sdk_emit_gpu_surface_text_input(view, NATIVE_SDK_GTK_GPU_INPUT_IME_COMMIT_COMPOSITION, "", 0, 0);
        return;
    }
    if (had_preedit) {
        native_sdk_gpu_surface_clear_preedit(view);
        native_sdk_emit_gpu_surface_text_input(view, NATIVE_SDK_GTK_GPU_INPUT_IME_CANCEL_COMPOSITION, "", 0, 0);
    }
    native_sdk_emit_gpu_surface_text_input(view, NATIVE_SDK_GTK_GPU_INPUT_TEXT_INPUT, text, 0, 0);
    /* The converted commit's trailing text_input consumes the runtime's
     * cancel grace itself; no synthetic disarm is owed. */
    view->gpu_cancel_disarm_pending = 0;
}

/* IM context preedit (composition) changed. Mirrors AppKit's setMarkedText:
 * non-empty preedit becomes ime_set_composition with a byte cursor into the
 * preedit text; an emptied preedit cancels the composition. */
static void native_sdk_gpu_im_preedit_changed(GtkIMContext *context, gpointer data) {
    native_sdk_gtk_native_view_t *view = data;
    if (!view || !context) return;
    char *preedit = NULL;
    PangoAttrList *attrs = NULL;
    gint cursor_chars = 0;
    gtk_im_context_get_preedit_string(context, &preedit, &attrs, &cursor_chars);
    if (attrs) pango_attr_list_unref(attrs);
    if (!preedit || !preedit[0]) {
        g_free(preedit);
        if (native_sdk_gpu_surface_has_preedit(view)) {
            native_sdk_gpu_surface_clear_preedit(view);
            native_sdk_emit_gpu_surface_text_input(view, NATIVE_SDK_GTK_GPU_INPUT_IME_CANCEL_COMPOSITION, "", 0, 0);
            /* A PLAIN cancel (no converted commit follows within this
             * filter pass): the resolving key's suppressed key_down owes
             * the runtime's cancel grace its disarm (see
             * gpu_cancel_disarm_pending). */
            view->gpu_cancel_disarm_pending = 1;
        }
        return;
    }

    const glong preedit_chars = g_utf8_strlen(preedit, -1);
    glong clamped_cursor = cursor_chars;
    if (clamped_cursor < 0) clamped_cursor = preedit_chars;
    if (clamped_cursor > preedit_chars) clamped_cursor = preedit_chars;
    const size_t cursor_bytes = (size_t)(g_utf8_offset_to_pointer(preedit, clamped_cursor) - preedit);

    free(view->gpu_preedit_text);
    view->gpu_preedit_text = strdup(preedit);
    native_sdk_emit_gpu_surface_text_input(view, NATIVE_SDK_GTK_GPU_INPUT_IME_SET_COMPOSITION, preedit, 1, cursor_bytes);
    g_free(preedit);
}

static double native_sdk_gpu_surface_width(native_sdk_gtk_native_view_t *view) {
    int width = view->widget ? gtk_widget_get_width(view->widget) : 0;
    if (width > 0) return (double)width;
    if (view->width > 0) return view->width;
    if (view->window && view->window->stack_root) {
        width = gtk_widget_get_width(view->window->stack_root);
        if (width > 0) return (double)width;
    }
    return 0;
}

static double native_sdk_gpu_surface_height(native_sdk_gtk_native_view_t *view) {
    int height = view->widget ? gtk_widget_get_height(view->widget) : 0;
    if (height > 0) return (double)height;
    if (view->height > 0) return view->height;
    if (view->window && view->window->stack_root) {
        height = gtk_widget_get_height(view->window->stack_root);
        if (height > 0) return (double)height;
    }
    return 0;
}

/* Emit a gpu_surface_resize when the widget's logical size or device scale
 * differ from the last emitted values. Returns 1 when an event was sent. */
static int native_sdk_gpu_surface_sync_geometry(native_sdk_gtk_native_view_t *view, double width, double height, double scale) {
    if (!view || !view->window || !view->window->host) return 0;
    if (width == view->gpu_emitted_width && height == view->gpu_emitted_height && scale == view->gpu_emitted_scale) return 0;
    view->gpu_emitted_width = width;
    view->gpu_emitted_height = height;
    view->gpu_emitted_scale = scale;
    native_sdk_emit(view->window->host, (native_sdk_gtk_event_t){
        .kind = NATIVE_SDK_GTK_EVENT_GPU_SURFACE_RESIZE,
        .window_id = view->window->id,
        .view_label = view->label,
        .view_label_len = view->label ? strlen(view->label) : 0,
        .x = view->x,
        .y = view->y,
        .width = width,
        .height = height,
        .scale = scale,
        .timestamp_ns = native_sdk_gpu_timestamp_ns(),
    });
    return 1;
}

/* notify::scale-factor on the drawing area (e.g. the window moved to a
 * monitor with a different device scale): report the new scale immediately
 * instead of waiting for the next frame tick, so the runtime can rebuild its
 * pixel buffers at the new density. */
static void native_sdk_gpu_surface_scale_changed(GObject *object, GParamSpec *pspec, gpointer data) {
    (void)object;
    (void)pspec;
    native_sdk_gtk_native_view_t *view = data;
    if (!view || !view->widget) return;
    const double width = native_sdk_gpu_surface_width(view);
    const double height = native_sdk_gpu_surface_height(view);
    if (width <= 0 || height <= 0) return;
    const double scale = (double)gtk_widget_get_scale_factor(view->widget);
    if (native_sdk_gpu_surface_sync_geometry(view, width, height, scale)) {
        gtk_widget_queue_draw(view->widget);
    }
}

/* Advance the pacing clock for an emission that was SCHEDULED at
 * lastEmit + interval (the macOS host's clock discipline, mirrored):
 * stamping fire time would fold the timeout's delivery latency into
 * every period, so the paced loop would drift slow; stamping the
 * scheduled deadline keeps the average period exactly one frame
 * interval (jitter stays, drift doesn't). A fire more than one interval
 * late advances to the last GRID point at or before now — whole missed
 * intervals are skipped, never queued as a catch-up burst, and a
 * re-base from fire time (which would stretch every following period
 * by the delivery latency) never happens. */
static void native_sdk_gpu_surface_advance_pacing_clock(native_sdk_gtk_native_view_t *view) {
    const uint64_t now = native_sdk_gpu_timestamp_ns();
    if (view->gpu_last_emit_ns == 0) {
        view->gpu_last_emit_ns = now;
        return;
    }
    const uint64_t scheduled_ns = view->gpu_last_emit_ns + NATIVE_SDK_GTK_GPU_FRAME_INTERVAL_NS;
    if (now < scheduled_ns) {
        /* Fired before the deadline (timer granularity); re-basing at
         * now keeps the next delay a full interval. */
        view->gpu_last_emit_ns = now;
    } else {
        view->gpu_last_emit_ns = scheduled_ns + ((now - scheduled_ns) / NATIVE_SDK_GTK_GPU_FRAME_INTERVAL_NS) * NATIVE_SDK_GTK_GPU_FRAME_INTERVAL_NS;
    }
}

/* The single frame-event emission: view state (nonblank verdict, sample
 * color, buffer geometry) is the payload, so one event serves frame
 * requests and present completions alike. */
static void native_sdk_gpu_surface_emit_frame(native_sdk_gtk_native_view_t *view) {
    if (!view || !view->widget || !view->window || !view->window->host) return;

    const double width = native_sdk_gpu_surface_width(view);
    const double height = native_sdk_gpu_surface_height(view);
    const double scale = (double)gtk_widget_get_scale_factor(view->widget);
    if (width <= 0 || height <= 0) return;

    (void)native_sdk_gpu_surface_sync_geometry(view, width, height, scale);
    native_sdk_gpu_surface_advance_pacing_clock(view);

    view->gpu_frame_index += 1;
    native_sdk_emit(view->window->host, (native_sdk_gtk_event_t){
        .kind = NATIVE_SDK_GTK_EVENT_GPU_SURFACE_FRAME,
        .window_id = view->window->id,
        .view_label = view->label,
        .view_label_len = view->label ? strlen(view->label) : 0,
        .width = width,
        .height = height,
        .scale = scale,
        .frame_index = view->gpu_frame_index,
        .timestamp_ns = native_sdk_gpu_timestamp_ns(),
        .frame_interval_ns = NATIVE_SDK_GTK_GPU_FRAME_INTERVAL_NS,
        .nonblank = view->gpu_nonblank,
        .sample_color = view->gpu_sample_color,
    });
}

/* One-shot timeout body for the scheduled emission below. */
static gboolean native_sdk_gpu_surface_emit_scheduled(gpointer data) {
    native_sdk_gtk_native_view_t *view = data;
    if (!view) return G_SOURCE_REMOVE;
    /* Clear BEFORE emitting: the emission's engine dispatch may present
     * and re-arm the scheduler, and that arm must see the slot free. */
    view->gpu_emit_source = 0;
    native_sdk_gpu_surface_emit_frame(view);
    return G_SOURCE_REMOVE;
}

/* Schedule the surface's next frame event on the frame-interval grid.
 * At most one emission is ever in flight; producers arriving while it
 * is queued fold into it. Always fires through the main loop — a
 * request lands mid engine dispatch and a synchronous emission would
 * re-enter the engine — and the pacing clock's grid stamping keeps the
 * loop hop out of the period.
 *
 * The emission runs at G_PRIORITY_DEFAULT_IDLE (200), BELOW GTK's
 * layout (GTK_PRIORITY_RESIZE, 110) and paint (GDK_PRIORITY_REDRAW,
 * 120) sources — never at plain g_timeout_add's G_PRIORITY_DEFAULT (0).
 * The ordering is load-bearing: when an armed frame loop's cycle costs
 * more than one frame interval (a large software-rendered canvas),
 * every present re-arms at delay 0, and a default-priority timeout that
 * is ready on every main-loop iteration starves everything below it.
 * Presents keep landing in the retained pixel buffer and queue_draw
 * keeps requesting a repaint, but the paint source never dispatches:
 * the visible window freezes on stale glass for as long as the loop
 * stays armed, while input and model updates (also default priority)
 * keep flowing — layout and paint are the only casualties, so a resize
 * during the stall does not even re-layout. At idle priority the
 * pending paint and relayout win each cycle instead, so every presented
 * frame reaches the glass before the next frame event spins the engine
 * again. The idle law is untouched: nothing here ticks periodically,
 * an emission still exists only when a producer armed one.
 *
 * No occluded/minimized throttle here, DELIBERATELY. The macOS host
 * paces completions to a ~1 Hz heartbeat while the window is occluded
 * and the Windows host does the same while minimized, because each has
 * a reliable signal (the occlusion bit; IsIconic). GTK4 has none that
 * holds across backends: a toplevel fully covered by other windows is
 * not reported at all, minimize is invisible to the client on Wayland
 * (only the compositor knows), and the toplevel "suspended" state is
 * compositor-dependent, absent on X11, and can arrive seconds late or
 * never. Throttling on a signal that may never fire (or never clear)
 * would freeze visible windows on some desktops — worse than the CPU
 * cost it saves. If a dependable cross-backend visibility fact lands in
 * the toolkit's GTK floor, pace on it here exactly like the other
 * hosts: heartbeat while hidden, immediate re-arm on reveal. */
static void native_sdk_gpu_surface_schedule_frame_emission(native_sdk_gtk_native_view_t *view) {
    if (!view || !view->widget || !view->window || !view->window->host) return;
    if (view->gpu_emit_source) return;
    const uint64_t now = native_sdk_gpu_timestamp_ns();
    uint64_t delay_ns = 0;
    if (view->gpu_last_emit_ns > 0 && now < view->gpu_last_emit_ns + NATIVE_SDK_GTK_GPU_FRAME_INTERVAL_NS) {
        delay_ns = view->gpu_last_emit_ns + NATIVE_SDK_GTK_GPU_FRAME_INTERVAL_NS - now;
    }
    view->gpu_emit_source = g_timeout_add_full(G_PRIORITY_DEFAULT_IDLE, (guint)((delay_ns + 500000ull) / 1000000ull), native_sdk_gpu_surface_emit_scheduled, view, NULL);
}

/* Placeholder pump: arms the scheduler every 16 ms until the first
 * present lands, so the runtime's install choreography (fonts, first
 * rebuild, first present) has frame events to ride before any producer
 * exists. The first present retires it; steady state never ticks it. */
static gboolean native_sdk_gpu_surface_placeholder_tick(gpointer data) {
    native_sdk_gtk_native_view_t *view = data;
    if (!view || !view->widget || !view->window || !view->window->host) return G_SOURCE_REMOVE;
    if (view->gpu_presented) {
        view->gpu_frame_timer = 0;
        return G_SOURCE_REMOVE;
    }
    native_sdk_gpu_surface_schedule_frame_emission(view);
    return G_SOURCE_CONTINUE;
}

/* GtkDrawingArea resize: report the new logical size immediately (the
 * demand-driven scheduler has no poll to catch it) so the runtime can
 * re-render at the new geometry; its present re-arms the scheduler. */
static void native_sdk_gpu_surface_resized(GtkDrawingArea *area, int width, int height, gpointer data) {
    (void)area;
    (void)width;
    (void)height;
    native_sdk_gtk_native_view_t *view = data;
    if (!view || !view->widget) return;
    const double logical_width = native_sdk_gpu_surface_width(view);
    const double logical_height = native_sdk_gpu_surface_height(view);
    if (logical_width <= 0 || logical_height <= 0) return;
    const double scale = (double)gtk_widget_get_scale_factor(view->widget);
    if (native_sdk_gpu_surface_sync_geometry(view, logical_width, logical_height, scale)) {
        gtk_widget_queue_draw(view->widget);
    }
}

static void native_sdk_gpu_surface_draw(GtkDrawingArea *area, cairo_t *cr, int width, int height, gpointer data) {
    native_sdk_gtk_native_view_t *view = data;
    if (!view || !view->gpu_argb || view->gpu_buf_width <= 0 || view->gpu_buf_height <= 0) return;
    cairo_surface_t *surface = cairo_image_surface_create_for_data(view->gpu_argb, CAIRO_FORMAT_ARGB32, view->gpu_buf_width, view->gpu_buf_height, view->gpu_buf_stride);
    if (!surface || cairo_surface_status(surface) != CAIRO_STATUS_SUCCESS) {
        if (surface) cairo_surface_destroy(surface);
        return;
    }
    cairo_save(cr);
    /* The buffer is rendered at logical-size x scale-factor. Declare that
     * density as the surface's device scale so cairo maps one buffer pixel
     * to one device pixel; when the buffer matches the widget's current
     * scale exactly (the steady state), use nearest filtering for a
     * resample-free blit. Mid-resize frames where the buffer is stale
     * stretch with bilinear filtering until the next presented frame. */
    if (width > 0 && height > 0) {
        const double device_scale_x = (double)view->gpu_buf_width / (double)width;
        const double device_scale_y = (double)view->gpu_buf_height / (double)height;
        cairo_surface_set_device_scale(surface, device_scale_x, device_scale_y);
        const double widget_scale = (double)gtk_widget_get_scale_factor(GTK_WIDGET(area));
        const int exact = device_scale_x == widget_scale && device_scale_y == widget_scale;
        cairo_set_source_surface(cr, surface, 0, 0);
        cairo_pattern_set_filter(cairo_get_source(cr), exact ? CAIRO_FILTER_NEAREST : CAIRO_FILTER_BILINEAR);
    } else {
        cairo_set_source_surface(cr, surface, 0, 0);
        cairo_pattern_set_filter(cairo_get_source(cr), CAIRO_FILTER_BILINEAR);
    }
    cairo_paint(cr);
    cairo_restore(cr);
    cairo_surface_destroy(surface);
}

/* Begin the windowing system's interactive move from the window's last
 * recorded pointer press. Shared by the runtime `window_drag` channel
 * (native_sdk_gtk_start_window_drag) and the press-time drag-mirror
 * claim below. */
static void native_sdk_window_begin_interactive_move(native_sdk_gtk_window_t *win) {
    if (!win || !win->gtk_window) return;
    if (!win->last_press_device || win->last_press_time == 0) return;
    GdkSurface *surface = gtk_native_get_surface(GTK_NATIVE(win->gtk_window));
    if (!surface || !GDK_IS_TOPLEVEL(surface)) return;
    gdk_toplevel_begin_move(GDK_TOPLEVEL(surface), win->last_press_device,
                            win->last_press_button > 0 ? win->last_press_button : 1,
                            win->last_press_x, win->last_press_y, win->last_press_time);
}

/* A double press in a drag region follows the user's titlebar
 * double-click convention (the gtk-titlebar-double-click setting), the
 * same way the header bar itself would: toggle-maximize by default,
 * minimize/lower as configured, none disables it. The maximize variants
 * all toggle; a non-resizable window never maximizes. */
static void native_sdk_gtk_apply_titlebar_double_click(GtkWindow *window) {
    if (!window) return;
    char *configured = NULL;
    GtkSettings *settings = gtk_settings_get_default();
    if (settings) g_object_get(settings, "gtk-titlebar-double-click", &configured, NULL);
    const char *action = configured ? configured : "toggle-maximize";
    if (strncmp(action, "toggle-maximize", strlen("toggle-maximize")) == 0) {
        if (gtk_window_is_maximized(window)) {
            gtk_window_unmaximize(window);
        } else if (gtk_window_get_resizable(window)) {
            gtk_window_maximize(window);
        }
    } else if (strcmp(action, "minimize") == 0) {
        gtk_window_minimize(window);
    } else if (strcmp(action, "lower") == 0) {
        GdkSurface *surface = gtk_native_get_surface(GTK_NATIVE(window));
        if (surface && GDK_IS_TOPLEVEL(surface)) gdk_toplevel_lower(GDK_TOPLEVEL(surface));
    }
    g_free(configured);
}

static void native_sdk_window_apply_titlebar_double_click(native_sdk_gtk_window_t *win) {
    if (win) native_sdk_gtk_apply_titlebar_double_click(win->gtk_window);
}

/* A view-local logical point against the runtime-pushed drag mirror:
 * inside any exclusion rect -> not draggable (the widget keeps its
 * press), else inside any region rect -> draggable. */
static int native_sdk_gpu_point_in_drag_region(const native_sdk_gtk_native_view_t *view, double x, double y) {
    for (size_t i = 0; i < view->drag_region_count; i++) {
        const native_sdk_gtk_drag_region_t *rect = &view->drag_regions[i];
        if (!rect->exclusion) continue;
        if (x >= rect->x && x < rect->x + rect->width && y >= rect->y && y < rect->y + rect->height) return 0;
    }
    for (size_t i = 0; i < view->drag_region_count; i++) {
        const native_sdk_gtk_drag_region_t *rect = &view->drag_regions[i];
        if (rect->exclusion) continue;
        if (x >= rect->x && x < rect->x + rect->width && y >= rect->y && y < rect->y + rect->height) return 1;
    }
    return 0;
}

/* GDK numbers pointer buttons primary=1, MIDDLE=2, SECONDARY=3; the
 * runtime's pointer contract is primary=0, secondary=1, middle=2 (the
 * web/Win32 ordering, which the secondary-button context-menu check
 * depends on). A plain subtract-one swaps secondary and middle, so map
 * explicitly. Extra buttons (back/forward, 8+) keep the subtract-one
 * offset the runtime already expects for indices above 2. */
static int native_sdk_gpu_runtime_button(unsigned int gdk_button) {
    switch (gdk_button) {
        case GDK_BUTTON_PRIMARY: return 0;
        case GDK_BUTTON_SECONDARY: return 1;
        case GDK_BUTTON_MIDDLE: return 2;
        case 0: return 0;
        default: return (int)gdk_button - 1;
    }
}

static void native_sdk_gpu_pointer_pressed(GtkGestureClick *gesture, int n_press, double x, double y, gpointer data) {
    native_sdk_gtk_native_view_t *view = data;
    if (!view || !view->widget) return;
    gtk_widget_grab_focus(view->widget);
    view->gpu_pointer_x = x;
    view->gpu_pointer_y = y;
    const unsigned int gdk_button = gtk_gesture_single_get_current_button(GTK_GESTURE_SINGLE(gesture));
    const int button = native_sdk_gpu_runtime_button(gdk_button);
    const uint32_t modifiers = native_sdk_gpu_modifier_flags(gtk_event_controller_get_current_event_state(GTK_EVENT_CONTROLLER(gesture)));
    /* Stash the press for the widget `window_drag` channel: an
     * interactive window move must begin from the originating device,
     * button, position, and event time. */
    if (view->window) {
        GdkEvent *event = gtk_event_controller_get_current_event(GTK_EVENT_CONTROLLER(gesture));
        graphene_point_t window_point = { (float)x, (float)y };
        graphene_point_t translated;
        if (view->window->gtk_window &&
            gtk_widget_compute_point(view->widget, GTK_WIDGET(view->window->gtk_window), &window_point, &translated)) {
            window_point = translated;
        }
        view->window->last_press_device = event ? gdk_event_get_device(event) : NULL;
        view->window->last_press_time = event ? gdk_event_get_time(event) : GDK_CURRENT_TIME;
        /* gdk_toplevel_begin_move takes the GDK button number, so the
         * stash keeps GDK numbering — no runtime mapping here. */
        view->window->last_press_button = (int)gdk_button;
        view->window->last_press_x = window_point.x;
        view->window->last_press_y = window_point.y;
    }
    /* The drag-region mirror is consumed HERE, at the press — the GTK
     * reading of the Win32 host answering WM_NCHITTEST with HTCAPTION:
     * a primary press inside a markup `window-drag` region (and outside
     * its press-claiming exclusions) hands the gesture to the window
     * before the widget pipeline ever hears about it, so no widget is
     * left pressed while the compositor owns the pointer. A double
     * press applies the user's titlebar double-click convention instead
     * of beginning a move, exactly like the real titlebar. */
    if (button == 0 && view->window && native_sdk_gpu_point_in_drag_region(view, x, y)) {
        view->gpu_drag_claimed_press = 1;
        if (n_press >= 2) {
            native_sdk_window_apply_titlebar_double_click(view->window);
        } else {
            native_sdk_window_begin_interactive_move(view->window);
        }
        return;
    }
    view->gpu_pointer_down = 1;
    native_sdk_emit_gpu_surface_input(view, NATIVE_SDK_GTK_GPU_INPUT_POINTER_DOWN, x, y, button, 0, 0, "", "", modifiers);
}

static void native_sdk_gpu_pointer_released(GtkGestureClick *gesture, int n_press, double x, double y, gpointer data) {
    (void)n_press;
    native_sdk_gtk_native_view_t *view = data;
    if (!view) return;
    view->gpu_pointer_down = 0;
    view->gpu_pointer_x = x;
    view->gpu_pointer_y = y;
    /* The matching release of a drag-claimed press: the widget pipeline
     * never saw the down, so it must not see an orphaned up either. */
    if (view->gpu_drag_claimed_press) {
        view->gpu_drag_claimed_press = 0;
        return;
    }
    const int button = native_sdk_gpu_runtime_button(gtk_gesture_single_get_current_button(GTK_GESTURE_SINGLE(gesture)));
    const uint32_t modifiers = native_sdk_gpu_modifier_flags(gtk_event_controller_get_current_event_state(GTK_EVENT_CONTROLLER(gesture)));
    native_sdk_emit_gpu_surface_input(view, NATIVE_SDK_GTK_GPU_INPUT_POINTER_UP, x, y, button, 0, 0, "", "", modifiers);
}

static void native_sdk_gpu_pointer_cancelled(GtkGesture *gesture, GdkEventSequence *sequence, gpointer data) {
    (void)gesture;
    (void)sequence;
    native_sdk_gtk_native_view_t *view = data;
    if (!view) return;
    /* The pressed sequence was cancelled - the grab transferred (an
     * interactive window move beginning) or broken (a compositor grab,
     * widget reparenting). A drag-claimed press consumed the down before
     * the widget pipeline heard it, so it rolls back silently; a press
     * the pipeline DID see rolls back like a Win32 capture loss, so no
     * widget stays pressed and later leave events are not suppressed by
     * a stale pressed flag. */
    if (view->gpu_drag_claimed_press) {
        view->gpu_drag_claimed_press = 0;
        view->gpu_pointer_down = 0;
        return;
    }
    if (!view->gpu_pointer_down) return;
    view->gpu_pointer_down = 0;
    native_sdk_emit_gpu_surface_input(view, NATIVE_SDK_GTK_GPU_INPUT_POINTER_CANCEL, view->gpu_pointer_x, view->gpu_pointer_y, 0, 0, 0, "", "", 0);
}

static void native_sdk_gpu_pointer_motion(GtkEventControllerMotion *controller, double x, double y, gpointer data) {
    native_sdk_gtk_native_view_t *view = data;
    if (!view) return;
    view->gpu_pointer_x = x;
    view->gpu_pointer_y = y;
    const uint32_t modifiers = native_sdk_gpu_modifier_flags(gtk_event_controller_get_current_event_state(GTK_EVENT_CONTROLLER(controller)));
    const int kind = view->gpu_pointer_down ? NATIVE_SDK_GTK_GPU_INPUT_POINTER_DRAG : NATIVE_SDK_GTK_GPU_INPUT_POINTER_MOVE;
    native_sdk_emit_gpu_surface_input(view, kind, x, y, 0, 0, 0, "", "", modifiers);
}

static void native_sdk_gpu_pointer_leave(GtkEventControllerMotion *controller, gpointer data) {
    native_sdk_gtk_native_view_t *view = data;
    if (!view) return;
    /* The pointer left the canvas without a press in flight: the
     * window-leave edge the runtime retires hover state on (washes,
     * hover Msgs, tooltip intent), matching the AppKit host's
     * mouseExited. A leave DURING a click-gesture press is the pointer
     * wandering outside the widget mid-gesture, not abandoning it -
     * the press's own release, gesture cancel, or the runtime's
     * outside-release check settles that, so a mid-press leave emits
     * nothing here. */
    if (view->gpu_pointer_down) return;
    const uint32_t modifiers = native_sdk_gpu_modifier_flags(gtk_event_controller_get_current_event_state(GTK_EVENT_CONTROLLER(controller)));
    native_sdk_emit_gpu_surface_input(view, NATIVE_SDK_GTK_GPU_INPUT_POINTER_CANCEL, view->gpu_pointer_x, view->gpu_pointer_y, 0, 0, 0, "", "", modifiers);
}

static gboolean native_sdk_gpu_scroll(GtkEventControllerScroll *controller, double dx, double dy, gpointer data) {
    native_sdk_gtk_native_view_t *view = data;
    if (!view) return FALSE;
    double delta_x = dx;
    double delta_y = dy;
    int input_kind = NATIVE_SDK_GTK_GPU_INPUT_SCROLL;
#if GTK_CHECK_VERSION(4, 8, 0)
    if (gtk_event_controller_scroll_get_unit(controller) == GDK_SCROLL_UNIT_WHEEL) {
        delta_x *= 40.0;
        delta_y *= 40.0;
        input_kind = NATIVE_SDK_GTK_GPU_INPUT_DETENTED_SCROLL;
    }
#else
    delta_x *= 40.0;
    delta_y *= 40.0;
    input_kind = NATIVE_SDK_GTK_GPU_INPUT_DETENTED_SCROLL;
#endif
    const uint32_t modifiers = native_sdk_gpu_modifier_flags(gtk_event_controller_get_current_event_state(GTK_EVENT_CONTROLLER(controller)));
    native_sdk_emit_gpu_surface_input(view, input_kind, view->gpu_pointer_x, view->gpu_pointer_y, 0, delta_x, delta_y, "", "", modifiers);
    return TRUE;
}

static gboolean native_sdk_gpu_key_event(native_sdk_gtk_native_view_t *view, guint keyval, GdkModifierType state, int input_kind, int include_text) {
    char key_buffer[32];
    int uses_implicit_shift = 0;
    const char *key = native_sdk_shortcut_key_for_keyval(keyval, key_buffer, sizeof(key_buffer), &uses_implicit_shift);

    char text_buffer[8] = {0};
    if (include_text && input_kind == NATIVE_SDK_GTK_GPU_INPUT_KEY_DOWN &&
        (state & (GDK_CONTROL_MASK | GDK_ALT_MASK | GDK_META_MASK | GDK_SUPER_MASK)) == 0) {
        gunichar ch = gdk_keyval_to_unicode(keyval);
        if (ch >= 0x20 && ch != 0x7f) {
            int len = g_unichar_to_utf8(ch, text_buffer);
            text_buffer[len < 0 ? 0 : len] = '\0';
        }
    }

    if ((!key || !key[0]) && !text_buffer[0]) return FALSE;
    const uint32_t modifiers = native_sdk_gpu_modifier_flags(state);
    native_sdk_emit_gpu_surface_input(view, input_kind, view->gpu_pointer_x, view->gpu_pointer_y, 0, 0, 0, key, text_buffer, modifiers);
    return TRUE;
}

static gboolean native_sdk_gpu_key_pressed(GtkEventControllerKey *controller, guint keyval, guint keycode, GdkModifierType state, gpointer data) {
    native_sdk_gtk_native_view_t *view = data;
    if (!view) return FALSE;
    GdkEvent *event = gtk_event_controller_get_current_event(GTK_EVENT_CONTROLLER(controller));
    const int had_preedit = view->gpu_im_context && native_sdk_gpu_surface_has_preedit(view);
    if (view->gpu_im_context && event && gtk_im_context_filter_keypress(view->gpu_im_context, event)) {
        /* The IM context consumed the key. A key consumed WHILE a composition
         * is active (before the filter ran, or opened by it) is composition
         * machinery — candidate navigation, the confirming Enter, a
         * cancelling Escape — and belongs wholly to the input method:
         * surface nothing, or an app-level key consumer (a terminal) would
         * double the confirm into its own key handling. This covers both
         * synchronous IMs (the commit/cancel handlers ran inside the filter
         * call, clearing the preedit had_preedit captured) and asynchronous
         * ones (the preedit is still visible while the key is consumed). */
        if (had_preedit || native_sdk_gpu_surface_has_preedit(view)) {
            /* Remember the key — by PHYSICAL KEYCODE — so its release is
             * swallowed too: a key_up without its key_down would be an
             * orphan event, and the keyval would rename between press
             * and release if Shift lifts first. DEDUPLICATED: autorepeat
             * delivers many suppressed key_downs for one held key but
             * only one final release, so a repeat must not stack entries
             * a later ordinary release would then be eaten by. */
            size_t free_slot = G_N_ELEMENTS(view->gpu_suppressed_keycodes);
            gboolean recorded = FALSE;
            for (size_t i = 0; i < G_N_ELEMENTS(view->gpu_suppressed_keycodes); i++) {
                if (view->gpu_suppressed_keycodes[i] == keycode) {
                    recorded = TRUE;
                    break;
                }
                if (view->gpu_suppressed_keycodes[i] == 0 && free_slot == G_N_ELEMENTS(view->gpu_suppressed_keycodes)) {
                    free_slot = i;
                }
            }
            if (!recorded && free_slot < G_N_ELEMENTS(view->gpu_suppressed_keycodes)) {
                view->gpu_suppressed_keycodes[free_slot] = keycode;
            }
            /* A plain cancel armed the runtime's cancel-to-commit grace
             * expecting THIS key_down as its disarm: suppression owes it
             * a synthetic duplicate cancel instead (a no-op everywhere
             * but the grace probe), or the next ordinary text_input
             * would be mistaken for a converted commit. */
            if (view->gpu_cancel_disarm_pending) {
                view->gpu_cancel_disarm_pending = 0;
                native_sdk_emit_gpu_surface_text_input(view, NATIVE_SDK_GTK_GPU_INPUT_IME_CANCEL_COMPOSITION, "", 0, 0);
            }
            return TRUE;
        }
        /* Consumed with no composition anywhere in sight (the everyday
         * GtkIMContextSimple commit of a plain printable): committed text
         * and preedit updates already flowed through the commit /
         * preedit-changed handlers as text_input / ime_* events. Still
         * surface a key_down with an empty text payload so activation keys
         * (space, enter) and canvas key handlers keep firing; the runtime
         * only inserts text from key_down events that carry text, so nothing
         * is inserted twice. */
        (void)native_sdk_gpu_key_event(view, keyval, state, NATIVE_SDK_GTK_GPU_INPUT_KEY_DOWN, 0);
        return TRUE;
    }
    return native_sdk_gpu_key_event(view, keyval, state, NATIVE_SDK_GTK_GPU_INPUT_KEY_DOWN, 1);
}

static void native_sdk_gpu_key_released(GtkEventControllerKey *controller, guint keyval, guint keycode, GdkModifierType state, gpointer data) {
    native_sdk_gtk_native_view_t *view = data;
    if (!view) return;
    GdkEvent *event = gtk_event_controller_get_current_event(GTK_EVENT_CONTROLLER(controller));
    if (view->gpu_im_context && event) (void)gtk_im_context_filter_keypress(view->gpu_im_context, event);
    /* A composition-consumed key whose key_down was suppressed swallows
     * its release too (see gpu_suppressed_keycodes; matched by physical
     * keycode so a modifier lifted mid-hold cannot rename the key). */
    for (size_t i = 0; i < G_N_ELEMENTS(view->gpu_suppressed_keycodes); i++) {
        if (view->gpu_suppressed_keycodes[i] == keycode) {
            view->gpu_suppressed_keycodes[i] = 0;
            return;
        }
    }
    (void)native_sdk_gpu_key_event(view, keyval, state, NATIVE_SDK_GTK_GPU_INPUT_KEY_UP, 0);
}

static void native_sdk_gpu_focus_enter(GtkEventControllerFocus *controller, gpointer data) {
    (void)controller;
    native_sdk_gtk_native_view_t *view = data;
    if (view && view->gpu_im_context) gtk_im_context_focus_in(view->gpu_im_context);
}

static void native_sdk_gpu_focus_leave(GtkEventControllerFocus *controller, gpointer data) {
    (void)controller;
    native_sdk_gtk_native_view_t *view = data;
    if (!view || !view->gpu_im_context) return;
    /* Losing focus mid-composition cancels it, like AppKit's unmarkText-on-
     * resign path; reset the IM context so a stale compose state does not
     * leak into the next focus. */
    if (native_sdk_gpu_surface_has_preedit(view)) {
        native_sdk_gpu_surface_clear_preedit(view);
        native_sdk_emit_gpu_surface_text_input(view, NATIVE_SDK_GTK_GPU_INPUT_IME_CANCEL_COMPOSITION, "", 0, 0);
    }
    gtk_im_context_reset(view->gpu_im_context);
    gtk_im_context_focus_out(view->gpu_im_context);
    /* Pending suppressed releases die with the focus: their key_ups go
     * to whichever surface focuses next (or nowhere), and a stale entry
     * here would eat the same key's legitimate release after refocus. */
    memset(view->gpu_suppressed_keycodes, 0, sizeof(view->gpu_suppressed_keycodes));
    view->gpu_cancel_disarm_pending = 0;
}

static void native_sdk_setup_gpu_surface_view(native_sdk_gtk_native_view_t *view) {
    if (!view || !view->widget || view->kind != NATIVE_SDK_GTK_VIEW_GPU_SURFACE) return;

    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(view->widget), native_sdk_gpu_surface_draw, view, NULL);

    GtkGesture *click = gtk_gesture_click_new();
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(click), 0);
    g_signal_connect(click, "pressed", G_CALLBACK(native_sdk_gpu_pointer_pressed), view);
    g_signal_connect(click, "released", G_CALLBACK(native_sdk_gpu_pointer_released), view);
    g_signal_connect(click, "cancel", G_CALLBACK(native_sdk_gpu_pointer_cancelled), view);
    gtk_widget_add_controller(view->widget, GTK_EVENT_CONTROLLER(click));

    GtkEventController *motion = gtk_event_controller_motion_new();
    g_signal_connect(motion, "motion", G_CALLBACK(native_sdk_gpu_pointer_motion), view);
    g_signal_connect(motion, "leave", G_CALLBACK(native_sdk_gpu_pointer_leave), view);
    gtk_widget_add_controller(view->widget, motion);

    GtkEventController *scroll = gtk_event_controller_scroll_new(GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES);
    g_signal_connect(scroll, "scroll", G_CALLBACK(native_sdk_gpu_scroll), view);
    gtk_widget_add_controller(view->widget, scroll);

    GtkEventController *keys = gtk_event_controller_key_new();
    g_signal_connect(keys, "key-pressed", G_CALLBACK(native_sdk_gpu_key_pressed), view);
    g_signal_connect(keys, "key-released", G_CALLBACK(native_sdk_gpu_key_released), view);
    gtk_widget_add_controller(view->widget, keys);

    view->gpu_im_context = gtk_im_multicontext_new();
    gtk_im_context_set_client_widget(view->gpu_im_context, view->widget);
    g_signal_connect(view->gpu_im_context, "commit", G_CALLBACK(native_sdk_gpu_im_commit), view);
    g_signal_connect(view->gpu_im_context, "preedit-changed", G_CALLBACK(native_sdk_gpu_im_preedit_changed), view);

    GtkEventController *focus = gtk_event_controller_focus_new();
    g_signal_connect(focus, "enter", G_CALLBACK(native_sdk_gpu_focus_enter), view);
    g_signal_connect(focus, "leave", G_CALLBACK(native_sdk_gpu_focus_leave), view);
    gtk_widget_add_controller(view->widget, focus);

    g_signal_connect(view->widget, "notify::scale-factor", G_CALLBACK(native_sdk_gpu_surface_scale_changed), view);
    g_signal_connect(view->widget, "resize", G_CALLBACK(native_sdk_gpu_surface_resized), view);

    gtk_widget_grab_focus(view->widget);
    view->gpu_frame_timer = g_timeout_add(16, native_sdk_gpu_surface_placeholder_tick, view);
}

static void native_sdk_teardown_gpu_surface_view(native_sdk_gtk_native_view_t *view) {
    if (!view) return;
    if (view->gpu_frame_timer) {
        g_source_remove(view->gpu_frame_timer);
        view->gpu_frame_timer = 0;
    }
    if (view->gpu_emit_source) {
        g_source_remove(view->gpu_emit_source);
        view->gpu_emit_source = 0;
    }
    if (view->widget && view->kind == NATIVE_SDK_GTK_VIEW_GPU_SURFACE) {
        gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(view->widget), NULL, NULL, NULL);
        g_signal_handlers_disconnect_by_data(view->widget, view);
    }
    if (view->gpu_im_context) {
        g_signal_handlers_disconnect_by_data(view->gpu_im_context, view);
        gtk_im_context_set_client_widget(view->gpu_im_context, NULL);
        g_object_unref(view->gpu_im_context);
        view->gpu_im_context = NULL;
    }
    native_sdk_gpu_surface_clear_preedit(view);
    free(view->gpu_argb);
    view->gpu_argb = NULL;
    view->gpu_buf_width = 0;
    view->gpu_buf_height = 0;
    view->gpu_buf_stride = 0;
}

static void native_sdk_apply_native_view_frame(native_sdk_gtk_native_view_t *view) {
    if (!view || !view->widget) return;
    GtkWidget *widget = view->widget;
    gtk_widget_set_halign(widget, GTK_ALIGN_START);
    gtk_widget_set_valign(widget, GTK_ALIGN_START);
    gtk_widget_set_size_request(widget, native_sdk_native_extent(view->width), native_sdk_native_extent(view->height));
    if (view->parent && view->parent[0]) {
        native_sdk_gtk_native_view_t *parent = native_sdk_find_native_view(view->window, view->parent);
        if (parent && parent->widget && GTK_IS_FIXED(parent->widget)) {
            gtk_fixed_move(GTK_FIXED(parent->widget), widget, view->x, view->y);
        }
        return;
    }
    gtk_widget_set_margin_start(widget, native_sdk_native_coord(view->x));
    gtk_widget_set_margin_top(widget, native_sdk_native_coord(view->y));
}

static void native_sdk_apply_native_view_text(native_sdk_gtk_native_view_t *view, const char *text) {
    if (!view || !view->widget || !text) return;
    GtkWidget *widget = view->widget;
    if (GTK_IS_CHECK_BUTTON(widget)) {
        gtk_check_button_set_label(GTK_CHECK_BUTTON(widget), text);
    } else if (GTK_IS_BUTTON(widget)) {
        gtk_button_set_label(GTK_BUTTON(widget), text);
    } else if (GTK_IS_LABEL(widget)) {
        gtk_label_set_text(GTK_LABEL(widget), text);
    } else if (GTK_IS_ENTRY(widget)) {
        gtk_entry_set_placeholder_text(GTK_ENTRY(widget), text);
    } else if (GTK_IS_BOX(widget) && view->kind == NATIVE_SDK_GTK_VIEW_SEGMENTED_CONTROL) {
        native_sdk_configure_segmented_widget(widget, text);
    }
}

static void native_sdk_apply_native_view_state(native_sdk_gtk_native_view_t *view, int update_text, const char *text) {
    if (!view || !view->widget) return;
    gtk_widget_set_visible(view->widget, view->visible != 0);
    gtk_widget_set_sensitive(view->widget, view->enabled != 0);
    if (update_text) native_sdk_apply_native_view_text(view, text);
    gtk_accessible_update_property(GTK_ACCESSIBLE(view->widget), GTK_ACCESSIBLE_PROPERTY_LABEL, native_sdk_native_accessibility_label(view), -1);
}

static void native_sdk_emit_native_action(GtkWidget *widget, gpointer data) {
    (void)widget;
    native_sdk_gtk_native_view_t *view = data;
    if (!view || !view->window || !view->command || !view->command[0]) return;
    native_sdk_emit(view->window->host, (native_sdk_gtk_event_t){
        .kind = NATIVE_SDK_GTK_EVENT_NATIVE_COMMAND,
        .window_id = view->window->id,
        .command_name = view->command,
        .command_name_len = strlen(view->command),
        .view_label = view->label ? view->label : "",
        .view_label_len = view->label ? strlen(view->label) : 0,
    });
}

static void native_sdk_configure_native_view_action(native_sdk_gtk_native_view_t *view) {
    if (!view || !view->widget) return;
    if (view->action_handler != 0) {
        g_signal_handler_disconnect(view->widget, view->action_handler);
        view->action_handler = 0;
    }
    if (GTK_IS_BOX(view->widget) && view->kind == NATIVE_SDK_GTK_VIEW_SEGMENTED_CONTROL) {
        GtkWidget *child = gtk_widget_get_first_child(view->widget);
        while (child) {
            g_signal_handlers_disconnect_by_data(child, view);
            if (GTK_IS_BUTTON(child)) {
                if (view->command && view->command[0]) g_signal_connect(child, "clicked", G_CALLBACK(native_sdk_emit_native_action), view);
            }
            child = gtk_widget_get_next_sibling(child);
        }
        return;
    }
    if (!view->command || !view->command[0]) return;
    if (GTK_IS_CHECK_BUTTON(view->widget)) {
        view->action_handler = g_signal_connect(view->widget, "toggled", G_CALLBACK(native_sdk_emit_native_action), view);
    } else if (GTK_IS_BUTTON(view->widget)) {
        view->action_handler = g_signal_connect(view->widget, "clicked", G_CALLBACK(native_sdk_emit_native_action), view);
    }
}

static void native_sdk_reorder_overlays(native_sdk_gtk_window_t *win) {
    if (!win || !win->stack_root) return;
    int placed[NATIVE_SDK_MAX_WEBVIEWS] = {0};
    int native_placed[NATIVE_SDK_MAX_NATIVE_VIEWS] = {0};
    /* GTK picks and paints later siblings on top, so ascending layer =
     * ascending sibling order. The window WebView participates with
     * `main_webview_layer` (default 0) and wins ties, keeping it the
     * bottom-most sibling for the classic overlays-above-main layout
     * while letting apps sink it under (or float it over) child views. */
    GtkWidget *previous = NULL;
    int main_placed = win->web_view ? 0 : 1;
    int total = win->webview_count + win->native_view_count + (main_placed ? 0 : 1);
    for (int pass = 0; pass < total; pass++) {
        int best_webview = -1;
        int best_native = -1;
        for (int i = 0; i < win->webview_count; i++) {
            if (!win->webviews[i].web_view) continue;
            if (placed[i]) continue;
            if (best_webview < 0 || win->webviews[i].layer < win->webviews[best_webview].layer) best_webview = i;
        }
        for (int i = 0; i < NATIVE_SDK_MAX_NATIVE_VIEWS; i++) {
            native_sdk_gtk_native_view_t *view = &win->native_views[i];
            if (!view->widget || (view->parent && view->parent[0])) continue;
            if (native_placed[i]) continue;
            if (best_native < 0 || view->layer < win->native_views[best_native].layer) best_native = i;
        }

        GtkWidget *next = NULL;
        if (!main_placed) {
            int take_main = 1;
            if (best_webview >= 0 && win->webviews[best_webview].layer < win->main_webview_layer) take_main = 0;
            if (best_native >= 0 && win->native_views[best_native].layer < win->main_webview_layer) take_main = 0;
            if (take_main) {
                next = GTK_WIDGET(win->web_view);
                main_placed = 1;
            }
        }
        if (!next && best_webview >= 0 && best_native >= 0) {
            if (win->webviews[best_webview].layer <= win->native_views[best_native].layer) {
                next = GTK_WIDGET(win->webviews[best_webview].web_view);
                placed[best_webview] = 1;
            } else {
                next = win->native_views[best_native].widget;
                native_placed[best_native] = 1;
            }
        } else if (!next && best_webview >= 0) {
            next = GTK_WIDGET(win->webviews[best_webview].web_view);
            placed[best_webview] = 1;
        } else if (!next && best_native >= 0) {
            next = win->native_views[best_native].widget;
            native_placed[best_native] = 1;
        }
        if (!next) break;

        gtk_widget_insert_after(next, GTK_WIDGET(win->stack_root), previous);
        previous = next;
    }
}

static void native_sdk_clear_native_view(native_sdk_gtk_window_t *win, native_sdk_gtk_native_view_t *view);

static void native_sdk_remove_native_children(native_sdk_gtk_window_t *win, const char *parent_label) {
    if (!win || !parent_label) return;
    for (int i = 0; i < NATIVE_SDK_MAX_NATIVE_VIEWS; i++) {
        native_sdk_gtk_native_view_t *child = &win->native_views[i];
        if (!child->label || !child->parent || strcmp(child->parent, parent_label) != 0) continue;
        native_sdk_clear_native_view(win, child);
    }
}

static void native_sdk_clear_native_view(native_sdk_gtk_window_t *win, native_sdk_gtk_native_view_t *view) {
    if (!view || !view->label) return;
    char *label = native_sdk_strndup(view->label, strlen(view->label));
    if (label) {
        native_sdk_remove_native_children(win, label);
        free(label);
    }
    native_sdk_teardown_gpu_surface_view(view);
    if (view->widget) {
        if (view->action_handler != 0) {
            g_signal_handler_disconnect(view->widget, view->action_handler);
            view->action_handler = 0;
        }
        if (view->parent && view->parent[0]) {
            native_sdk_gtk_native_view_t *parent = native_sdk_find_native_view(win, view->parent);
            if (parent && parent->widget && GTK_IS_FIXED(parent->widget)) {
                gtk_fixed_remove(GTK_FIXED(parent->widget), view->widget);
            } else {
                gtk_widget_unparent(view->widget);
            }
        } else if (win && win->stack_root) {
            gtk_overlay_remove_overlay(GTK_OVERLAY(win->stack_root), view->widget);
        } else {
            gtk_widget_unparent(view->widget);
        }
    }
    free(view->label);
    free(view->parent);
    free(view->role);
    free(view->accessibility_label);
    free(view->text);
    free(view->command);
    free(view->drag_regions);
    memset(view, 0, sizeof(*view));
    if (win && win->native_view_count > 0) win->native_view_count--;
}

static void native_sdk_clear_native_views(native_sdk_gtk_window_t *win) {
    if (!win) return;
    for (int i = 0; i < NATIVE_SDK_MAX_NATIVE_VIEWS; i++) {
        if (win->native_views[i].label) native_sdk_clear_native_view(win, &win->native_views[i]);
    }
    win->native_view_count = 0;
}

void native_sdk_set_web_resource(void *context, const native_sdk_resource_router_t *router) {
    native_sdk_gtk_host_t *host = context;
    const native_sdk_resource_router_t *old = host->resources;
    host->resources = router;
    if (old) old->cancel(old, NULL, NULL);
}

static void native_sdk_cancel_view_resources(native_sdk_gtk_window_t *win, WebKitWebView *view) {
    if (!view || !win || !win->host) return;
    const native_sdk_resource_router_t *router = win->host->resources;
    if (router) router->cancel(router, view, NULL);
}

static void native_sdk_clear_webview(native_sdk_gtk_window_t *win, native_sdk_gtk_webview_t *webview) {
    if (!webview) return;
    native_sdk_cancel_view_resources(win, webview->web_view);
    if (webview->web_view && win && win->stack_root) {
        gtk_overlay_remove_overlay(GTK_OVERLAY(win->stack_root), GTK_WIDGET(webview->web_view));
    }
    g_free(webview->reported_uri);
    g_free(webview->reported_title);
    g_free(webview->failed_uri);
    free(webview->label);
    free(webview->url);
    memset(webview, 0, sizeof(*webview));
}

static void native_sdk_remove_webview_at(native_sdk_gtk_window_t *win, int index) {
    if (!win || index < 0 || index >= win->webview_count) return;
    native_sdk_clear_webview(win, &win->webviews[index]);
    for (int i = index; i + 1 < win->webview_count; i++) {
        win->webviews[i] = win->webviews[i + 1];
    }
    memset(&win->webviews[win->webview_count - 1], 0, sizeof(win->webviews[win->webview_count - 1]));
    win->webview_count--;
}

static void native_sdk_clear_webviews(native_sdk_gtk_window_t *win) {
    if (!win) return;
    while (win->webview_count > 0) {
        native_sdk_remove_webview_at(win, win->webview_count - 1);
    }
}

static void native_sdk_clear_window(native_sdk_gtk_window_t *win) {
    if (!win) return;
    if (win->deferred_show_source) {
        g_source_remove(win->deferred_show_source);
        win->deferred_show_source = 0;
    }
    if (win->placement_settle_source) {
        g_source_remove(win->placement_settle_source);
        win->placement_settle_source = 0;
    }
    native_sdk_cancel_view_resources(win, win->web_view);
    native_sdk_clear_native_views(win);
    native_sdk_clear_webviews(win);
    native_sdk_clear_window_source(win);
    native_sdk_clear_blocked_load(win);
    free(win->label);
    free(win->title);
    memset(win, 0, sizeof(*win));
}

static char *native_sdk_origin_for_uri(const char *uri) {
    if (!uri || !uri[0]) return g_strdup("zero://inline");
    const char *scheme_end = strstr(uri, "://");
    if (!scheme_end) {
        /* No authority. about:, data: and blob: are inline content; any
         * other scheme (mailto:, tel:) names another app, so it is
         * "<scheme>://local" as the macOS host names it, and the app's own
         * zero://inline never covers it: external_links decides. */
        const size_t uri_len = strlen(uri);
        const size_t scheme_len = native_sdk_url_scheme_length(uri, uri_len);
        if (scheme_len == 0 || native_sdk_url_scheme_is(uri, scheme_len, "about") || native_sdk_url_scheme_is(uri, scheme_len, "data") || native_sdk_url_scheme_is(uri, scheme_len, "blob"))
            return g_strdup("zero://inline");
        char *scheme = g_ascii_strdown(uri, (gssize)scheme_len);
        char *origin = g_strdup_printf("%s://local", scheme);
        g_free(scheme);
        return origin;
    }
    size_t scheme_len = (size_t)(scheme_end - uri);
    if (scheme_len == 5 && strncmp(uri, "about", 5) == 0) {
        return g_strdup("zero://inline");
    }
    if (scheme_len == 4 && strncmp(uri, "file", 4) == 0) {
        return g_strdup("file://local");
    }
    const char *host_start = scheme_end + 3;
    const char *host_end = host_start;
    while (*host_end && *host_end != '/' && *host_end != '?' && *host_end != '#') host_end++;
    if (host_end == host_start) {
        return g_strdup_printf("%.*s://local", (int)scheme_len, uri);
    }
    return g_strndup(uri, (gsize)(host_end - uri));
}

static int native_sdk_policy_wildcard_prefix_has_path(const char *prefix, size_t prefix_len) {
    if (!prefix || prefix_len == 0) return 0;
    const char *end = prefix + prefix_len;
    const char *scheme_end = strstr(prefix, "://");
    if (!scheme_end || scheme_end >= end) return 0;
    const char *host_start = scheme_end + 3;
    if (host_start >= end) return 0;
    const char *slash = memchr(host_start, '/', (size_t)(end - host_start));
    return slash && slash > host_start;
}

static int native_sdk_policy_list_matches(char **values, int count, const char *uri) {
    char *origin = native_sdk_origin_for_uri(uri);
    int matched = 0;
    for (int i = 0; i < count && !matched; i++) {
        const char *value = values[i];
        size_t len = strlen(value);
        if (strcmp(value, "*") == 0 || strcmp(value, origin) == 0 || (uri && strcmp(value, uri) == 0)) {
            matched = 1;
        } else if (len > 0 && value[len - 1] == '*') {
            size_t prefix_len = len - 1;
            matched = uri && native_sdk_policy_wildcard_prefix_has_path(value, prefix_len) && strncmp(uri, value, prefix_len) == 0;
        }
    }
    g_free(origin);
    return matched;
}

static int native_sdk_child_allows_uri(const native_sdk_webview_policy_t *policy, const char *uri) {
    char *origin = native_sdk_origin_for_uri(uri);
    int allowed = native_sdk_webview_allows(policy, uri, origin);
    g_free(origin);
    return allowed;
}

static int native_sdk_allows_view_url(native_sdk_gtk_host_t *host, const char *label, const char *uri) {
    const native_sdk_webview_policy_t *policy = native_sdk_webview_policy(host->webview_policies, label);
    if (policy) return native_sdk_child_allows_uri(policy, uri);
    return native_sdk_policy_list_matches(host->allowed_origins, host->allowed_origins_count, uri);
}

/* security.navigation.external_links.allowed_urls against a URL a page
 * navigates to or asks a new window for, by the rules in
 * ../external_url_policy.h: "*" is every http(s) URL, other schemes only
 * when an entry names them. An entry that is exactly an http(s) URL's
 * origin, such as https://example.com, also allows the URL, as it always
 * has for page links (app code's openExternalUrl matches it exactly). */
static int native_sdk_external_list_matches(char **values, int count, const char *uri) {
    if (!uri) return 0;
    const size_t uri_len = strlen(uri);
    const int web = native_sdk_url_is_web(uri, uri_len);
    char *origin = web ? native_sdk_origin_for_uri(uri) : NULL;
    int matched = 0;
    for (int i = 0; i < count && !matched; i++) {
        const char *value = values[i];
        matched = native_sdk_external_url_entry_matches(value, strlen(value), uri, uri_len) || (origin && strcmp(value, origin) == 0);
    }
    g_free(origin);
    return matched;
}

#if NATIVE_SDK_HAS_WEBKITGTK
/* The resources/ directory of a packaged Linux artifact: `native package`
 * stages the executable in bin/ and the app-relative asset tree in
 * resources/ beside it, and an AppImage runs that same tree from its
 * mount. NULL when the executable is not in a bin/ directory. */
static const char *native_sdk_packaged_resources_dir(void) {
    static gsize resolved = 0;
    static char *directory = NULL;
    if (g_once_init_enter(&resolved)) {
        char *exe = g_file_read_link("/proc/self/exe", NULL);
        if (exe) {
            char *bin = g_path_get_dirname(exe);
            char *bin_name = g_path_get_basename(bin);
            if (strcmp(bin_name, "bin") == 0) {
                char *artifact = g_path_get_dirname(bin);
                directory = g_build_filename(artifact, "resources", NULL);
                g_free(artifact);
            }
            g_free(bin_name);
            g_free(bin);
            g_free(exe);
        }
        g_once_init_leave(&resolved, 1);
    }
    return directory;
}

/* A relative WebView asset root names a directory of the packaged asset
 * tree when the app runs from a package, the tree the macOS host finds in
 * its bundle's Resources and the Windows host in resources\. In
 * development it stays relative to the working directory. */
static char *native_sdk_asset_root_path(const char *root) {
    const int current = !root[0] || strcmp(root, ".") == 0;
    if (root[0] != '/') {
        const char *resources = native_sdk_packaged_resources_dir();
        if (resources) {
            char *candidate = current ? g_strdup(resources) : g_build_filename(resources, root, NULL);
            if (g_file_test(candidate, G_FILE_TEST_IS_DIR)) return candidate;
            g_free(candidate);
        }
    }
    return g_strdup(current ? "." : root);
}

static int native_sdk_path_is_safe(const char *path) {
    if (!path || !path[0]) return 0;
    if (path[0] == '/' || strchr(path, '\\')) return 0;
    const char *segment = path;
    while (*segment) {
        const char *slash = strchr(segment, '/');
        size_t len = slash ? (size_t)(slash - segment) : strlen(segment);
        if (len == 0) return 0;
        if ((len == 1 && segment[0] == '.') || (len == 2 && segment[0] == '.' && segment[1] == '.')) return 0;
        if (!slash) break;
        segment = slash + 1;
    }
    return 1;
}

static const char *native_sdk_bridge_script(void) {
    return
        "(function(){"
        "if(window.zero&&window.zero.invoke){return;}"
        "var pending=new Map();"
        "var listeners=new Map();"
        "var pageId=Array.from(crypto.getRandomValues(new Uint32Array(4)),function(n){return n.toString(16).padStart(8,'0');}).join('');var nextId=1;"
        "function post(message){"
        "window.webkit.messageHandlers.nativeSdkBridge.postMessage(message);"
        "}"
        "function complete(response){"
        "var id=response&&response.id!=null?String(response.id):'';"
        "var entry=pending.get(id);"
        "if(!entry){return;}"
        "pending.delete(id);"
        "if(response.ok){entry.resolve(response.result===undefined?null:response.result);return;}"
        "var errorInfo=response.error||{};"
        "var error=new Error(errorInfo.message||'Native command failed');"
        "error.code=errorInfo.code||'internal_error';"
        "entry.reject(error);"
        "}"
        "function invoke(command,payload){"
        "if(typeof command!=='string'||command.length===0){return Promise.reject(new TypeError('command must be a non-empty string'));}"
        "var id=pageId+':'+nextId++;"
        "var envelope=JSON.stringify({id:id,command:command,payload:payload===undefined?null:payload});"
        "return new Promise(function(resolve,reject){"
        "pending.set(id,{resolve:resolve,reject:reject});"
        "try{post(envelope);}catch(error){pending.delete(id);reject(error);}"
        "});"
        "}"
        "function selector(value){if(value===undefined)return {};return typeof value==='number'?{id:value}:{label:String(value)};}"
        "function ensureString(value,name){if(typeof value!=='string'||value.length===0){throw new TypeError(name+' must be a non-empty string');}return value;}"
        "function ensureText(value,name){if(typeof value!=='string'){throw new TypeError(name+' must be a string');}return value;}"
        "function ensureNumber(value,name){if(typeof value!=='number'||!isFinite(value)){throw new TypeError(name+' must be a finite number');}return value;}"
        "function commandPayload(value){if(typeof value==='string'){return {name:ensureString(value,'command')};}value=value||{};var name=value.name!=null?value.name:value.id;return {name:ensureString(name,'command')};}"
        "function validateWebViewSelector(options){if(options.label!=null){ensureString(options.label,'label');}if(options.windowId!=null&&(typeof options.windowId!=='number'||!isFinite(options.windowId)||options.windowId<0||Math.floor(options.windowId)!==options.windowId)){throw new TypeError('windowId must be a non-negative integer');}}"
        "function framePayload(options){options=options||{};validateWebViewSelector(options);var frame=options.frame||options;return {label:options.label,windowId:options.windowId,url:options.url,frame:{x:frame.x==null?0:ensureNumber(frame.x,'frame.x'),y:frame.y==null?0:ensureNumber(frame.y,'frame.y'),width:ensureNumber(frame.width,'frame.width'),height:ensureNumber(frame.height,'frame.height')}};}"
        "function createPayload(options){options=options||{};ensureString(options.url,'url');var payload=framePayload(options);if(options.layer!=null){payload.layer=ensureNumber(options.layer,'layer');}if(options.transparent!=null){payload.transparent=!!options.transparent;}if(options.bridge!=null){payload.bridge=!!options.bridge;}if(options.visible!=null){payload.visible=!!options.visible;}return payload;}"
        "function navigatePayload(options){options=options||{};validateWebViewSelector(options);ensureString(options.url,'url');return {label:options.label,windowId:options.windowId,url:options.url};}"
        "function closePayload(options){options=options||{};validateWebViewSelector(options);return {label:options.label,windowId:options.windowId};}"
        "function webviewHandle(info){return Object.freeze(Object.assign({},info,{setFrame:function(frame){return webviews.setFrame({label:info.label,windowId:info.windowId,frame:frame});},navigate:function(url){return webviews.navigate({label:info.label,windowId:info.windowId,url:url});},setZoom:function(zoom){return webviews.setZoom({label:info.label,windowId:info.windowId,zoom:zoom});},setLayer:function(layer){return webviews.setLayer({label:info.label,windowId:info.windowId,layer:layer});},close:function(){return webviews.close({label:info.label,windowId:info.windowId});}}));}"
        "function validateViewSelector(options){options=options||{};ensureString(options.label,'label');if(options.windowId!=null&&(typeof options.windowId!=='number'||!isFinite(options.windowId)||options.windowId<0||Math.floor(options.windowId)!==options.windowId)){throw new TypeError('windowId must be a non-negative integer');}}"
        "function viewSelectorPayload(options){if(typeof options==='string'){return {label:ensureString(options,'label')};}options=options||{};validateViewSelector(options);return {label:options.label,windowId:options.windowId};}"
        "function optionalFramePayload(options){var frame=options.frame||((options.x!=null||options.y!=null||options.width!=null||options.height!=null)?options:null);if(!frame){return null;}return {x:frame.x==null?0:ensureNumber(frame.x,'frame.x'),y:frame.y==null?0:ensureNumber(frame.y,'frame.y'),width:ensureNumber(frame.width,'frame.width'),height:ensureNumber(frame.height,'frame.height')};}"
        "function viewCreatePayload(options){options=options||{};validateViewSelector(options);ensureString(options.kind,'kind');var payload={label:options.label,kind:options.kind,windowId:options.windowId};var frame=optionalFramePayload(options);if(frame){payload.frame=frame;}if(options.parent!=null){payload.parent=ensureString(options.parent,'parent');}if(options.role!=null){payload.role=ensureText(options.role,'role');}if(options.accessibilityLabel!=null){payload.accessibilityLabel=ensureText(options.accessibilityLabel,'accessibilityLabel');}if(options.text!=null){payload.text=ensureText(options.text,'text');}if(options.command!=null){payload.command=ensureText(options.command,'command');}if(options.url!=null){payload.url=ensureString(options.url,'url');}if(options.layer!=null){payload.layer=ensureNumber(options.layer,'layer');}if(options.visible!=null){payload.visible=!!options.visible;}if(options.enabled!=null){payload.enabled=!!options.enabled;}if(options.transparent!=null){payload.transparent=!!options.transparent;}if(options.bridge!=null){payload.bridge=!!options.bridge;}return payload;}"
        "function viewPatchPayload(options){options=options||{};validateViewSelector(options);var payload={label:options.label,windowId:options.windowId};var frame=optionalFramePayload(options);if(frame){payload.frame=frame;}if(options.layer!=null){payload.layer=ensureNumber(options.layer,'layer');}if(options.visible!=null){payload.visible=!!options.visible;}if(options.enabled!=null){payload.enabled=!!options.enabled;}if(options.role!=null){payload.role=ensureText(options.role,'role');}if(options.accessibilityLabel!=null){payload.accessibilityLabel=ensureText(options.accessibilityLabel,'accessibilityLabel');}if(options.text!=null){payload.text=ensureText(options.text,'text');}if(options.command!=null){payload.command=ensureText(options.command,'command');}if(options.url!=null){payload.url=ensureString(options.url,'url');}return payload;}"
        "function viewFramePayload(options){options=options||{};validateViewSelector(options);var frame=options.frame||options;return {label:options.label,windowId:options.windowId,frame:{x:frame.x==null?0:ensureNumber(frame.x,'frame.x'),y:frame.y==null?0:ensureNumber(frame.y,'frame.y'),width:ensureNumber(frame.width,'frame.width'),height:ensureNumber(frame.height,'frame.height')}};}"
        "function viewVisiblePayload(options){options=options||{};validateViewSelector(options);if(options.visible==null){throw new TypeError('visible is required');}return {label:options.label,windowId:options.windowId,visible:!!options.visible};}"
        "function viewHandle(info){return Object.freeze(Object.assign({},info,{update:function(patch){return views.update(Object.assign({},patch||{},{label:info.label,windowId:info.windowId}));},setFrame:function(frame){return views.setFrame({label:info.label,windowId:info.windowId,frame:frame});},setVisible:function(visible){return views.setVisible({label:info.label,windowId:info.windowId,visible:visible});},focus:function(){return views.focus({label:info.label,windowId:info.windowId});},close:function(){return views.close({label:info.label,windowId:info.windowId});}}));}"
        "function on(name,callback){if(typeof callback!=='function'){throw new TypeError('callback must be a function');}var set=listeners.get(name);if(!set){set=new Set();listeners.set(name,set);}set.add(callback);return function(){off(name,callback);};}"
        "function off(name,callback){var set=listeners.get(name);if(set){set.delete(callback);if(set.size===0){listeners.delete(name);}}}"
        "function emit(name,detail){var set=listeners.get(name);if(set){Array.from(set).forEach(function(callback){callback(detail);});}window.dispatchEvent(new CustomEvent('native-sdk:'+name,{detail:detail}));}"
        "var commands=Object.freeze({"
        "invoke:function(value){return invoke('native-sdk.command.invoke',commandPayload(value));},"
        "list:function(){return invoke('native-sdk.command.list',{});}"
        "});"
        "var windows=Object.freeze({"
        "create:function(options){return invoke('native-sdk.window.create',options||{});},"
        "list:function(){return invoke('native-sdk.window.list',{});},"
        "focus:function(value){return invoke('native-sdk.window.focus',selector(value));},"
        "minimize:function(value){return invoke('native-sdk.window.minimize',selector(value));},"
        "maximize:function(value){return invoke('native-sdk.window.maximize',selector(value));},"
        "unmaximize:function(value){return invoke('native-sdk.window.unmaximize',selector(value));},"
        "requestClose:function(value){return invoke('native-sdk.window.requestClose',selector(value));},"
        "close:function(value){return invoke('native-sdk.window.close',selector(value));}"
        "});"
        "function parseUpdateStatus(text){"
        "var status={downgrade:false};"
        "text.split('\\n').forEach(function(line){"
        "if(line==='downgrade'){status.downgrade=true;return;}"
        "if(line.indexOf('last updated ')===0){status.lastUpdated=line.slice(13);return;}"
        "if(line.indexOf('install failed ')===0){status.installFailed=line.slice(15);return;}"
        "var i=line.indexOf(' '),key=line.slice(0,i),value=line.slice(i+1);"
        "switch(key){case 'size':case 'received':case 'percent':status[key]=Number(value);break;"
        "case 'state':case 'installed':case 'channel':case 'version':case 'reason':case 'error':case 'authorization':status[key]=value;break;}"
        "});return status;}"
        "var updates=Object.freeze({"
        "status:function(){return invoke('native-sdk.updates.status',{}).then(parseUpdateStatus);},"
        "check:function(){return invoke('native-sdk.updates.check',{});},"
        "download:function(){return invoke('native-sdk.updates.download',{});},"
        "cancel:function(){return invoke('native-sdk.updates.cancel',{});},"
        "discard:function(){return invoke('native-sdk.updates.discard',{});},"
        "notes:function(){return invoke('native-sdk.updates.notes',{});},"
        "restart:function(){return invoke('native-sdk.updates.restart',{});},"
        "setChannel:function(name){return invoke('native-sdk.updates.channel',{channel:ensureString(name,'channel')});},"
        "onStatus:function(callback){if(typeof callback!=='function')throw new TypeError('callback must be a function');return on('updates:status',function(text){callback(parseUpdateStatus(text));});}"
        "});"
        "var dialogs=Object.freeze({"
        "openFile:function(options){return invoke('native-sdk.dialog.openFile',options||{});},"
        "saveFile:function(options){return invoke('native-sdk.dialog.saveFile',options||{});},"
        "showMessage:function(options){return invoke('native-sdk.dialog.showMessage',options||{});}"
        "});"
        "function clipboardReadPayload(value){value=value||{};return {mimeType:ensureString(value.mimeType||value.type||'text/plain','mimeType')};}"
        "function clipboardWritePayload(value){if(typeof value==='string'){return {mimeType:'text/plain',data:value};}value=value||{};var data=value.data!=null?value.data:(value.text!=null?value.text:value.value);return {mimeType:ensureString(value.mimeType||value.type||'text/plain','mimeType'),data:ensureText(data,'data')};}"
        "var clipboard=Object.freeze({"
        "readText:function(){return invoke('native-sdk.clipboard.readText',{});},"
        "writeText:function(value){var text=typeof value==='string'?value:(value||{}).text;return invoke('native-sdk.clipboard.writeText',{text:ensureText(text,'text')});},"
        "read:function(value){return invoke('native-sdk.clipboard.read',clipboardReadPayload(value));},"
        "write:function(value){return invoke('native-sdk.clipboard.write',clipboardWritePayload(value));}"
        "});"
        "var os=Object.freeze({"
        "openUrl:function(value){var options=typeof value==='string'?{url:value}:(value||{});return invoke('native-sdk.os.openUrl',{url:ensureString(options.url,'url')});},"
        "showNotification:function(value){var options=typeof value==='string'?{title:value}:(value||{});var payload={title:ensureString(options.title,'title')};if(options.id!=null){payload.id=ensureString(options.id,'id');}if(options.subtitle!=null){payload.subtitle=ensureString(options.subtitle,'subtitle');}if(options.body!=null){payload.body=ensureString(options.body,'body');}if(options.actionLabel!=null){payload.actionLabel=ensureString(options.actionLabel,'actionLabel');}if(options.actionCommand!=null){payload.actionCommand=ensureString(options.actionCommand,'actionCommand');}if(options.activationCommand!=null){payload.activationCommand=ensureString(options.activationCommand,'activationCommand');}return invoke('native-sdk.os.showNotification',payload);},"
        "revealPath:function(value){var options=typeof value==='string'?{path:value}:(value||{});return invoke('native-sdk.os.revealPath',{path:ensureString(options.path,'path')});},"
        "addRecentDocument:function(value){var options=typeof value==='string'?{path:value}:(value||{});return invoke('native-sdk.os.addRecentDocument',{path:ensureString(options.path,'path')});},"
        "clearRecentDocuments:function(){return invoke('native-sdk.os.clearRecentDocuments',{});}"
        "});"
        "function credentialPayload(value){value=value||{};return {service:ensureString(value.service,'service'),account:ensureString(value.account,'account')};}"
        "function credentialSetPayload(value){var payload=credentialPayload(value);payload.secret=ensureString(value.secret!=null?value.secret:value.value,'secret');return payload;}"
        "var credentials=Object.freeze({"
        "set:function(value){return invoke('native-sdk.credentials.set',credentialSetPayload(value));},"
        "get:function(value){return invoke('native-sdk.credentials.get',credentialPayload(value));},"
        "delete:function(value){return invoke('native-sdk.credentials.delete',credentialPayload(value));}"
        "});"
        "function platformFeaturePayload(value){if(typeof value==='string'){return {feature:ensureString(value,'feature')};}value=value||{};return {feature:ensureString(value.feature!=null?value.feature:value.name,'feature')};}"
        "var platform=Object.freeze({"
        "supports:function(value){return invoke('native-sdk.platform.supports',platformFeaturePayload(value));},"
        "webEngine:function(){return invoke('native-sdk.platform.webEngine',{});}"
        "});"
        "function zoomPayload(options){options=options||{};validateWebViewSelector(options);return {label:options.label,windowId:options.windowId,zoom:ensureNumber(options.zoom,'zoom')};}"
        "function layerPayload(options){options=options||{};validateWebViewSelector(options);return {label:options.label,windowId:options.windowId,layer:ensureNumber(options.layer,'layer')};}"
        "var webviews=Object.freeze({"
        "create:function(options){return invoke('native-sdk.webview.create',createPayload(options)).then(webviewHandle);},"
        "list:function(){return invoke('native-sdk.webview.list',{});},"
        "setFrame:function(options){return invoke('native-sdk.webview.setFrame',framePayload(options));},"
        "navigate:function(options){return invoke('native-sdk.webview.navigate',navigatePayload(options));},"
        "goBack:function(options){return invoke('native-sdk.webview.goBack',closePayload(options));},"
        "goForward:function(options){return invoke('native-sdk.webview.goForward',closePayload(options));},"
        "reload:function(options){return invoke('native-sdk.webview.reload',closePayload(options));},"
        "stop:function(options){return invoke('native-sdk.webview.stop',closePayload(options));},"
        "setZoom:function(options){return invoke('native-sdk.webview.setZoom',zoomPayload(options));},"
        "setLayer:function(options){return invoke('native-sdk.webview.setLayer',layerPayload(options));},"
        "close:function(options){return invoke('native-sdk.webview.close',closePayload(options));}"
        "});"
        "var views=Object.freeze({"
        "create:function(options){return invoke('native-sdk.view.create',viewCreatePayload(options)).then(viewHandle);},"
        "list:function(){return invoke('native-sdk.view.list',{});},"
        "update:function(options,patch){if(typeof options==='string'){return invoke('native-sdk.view.update',viewPatchPayload(Object.assign({},patch||{},{label:options}))).then(viewHandle);}"
        "return invoke('native-sdk.view.update',viewPatchPayload(options)).then(viewHandle);},"
        "setFrame:function(options){return invoke('native-sdk.view.setFrame',viewFramePayload(options)).then(viewHandle);},"
        "setVisible:function(options){return invoke('native-sdk.view.setVisible',viewVisiblePayload(options)).then(viewHandle);},"
        "focus:function(options){return invoke('native-sdk.view.focus',viewSelectorPayload(options)).then(viewHandle);},"
        "focusNext:function(options){options=options||{};return invoke('native-sdk.view.focusNext',{windowId:options.windowId}).then(viewHandle);},"
        "focusPrevious:function(options){options=options||{};return invoke('native-sdk.view.focusPrevious',{windowId:options.windowId}).then(viewHandle);},"
        "close:function(options){return invoke('native-sdk.view.close',viewSelectorPayload(options));}"
        "});"
        NATIVE_SDK_LAUNCHES_SOURCE
        "Object.defineProperty(window,'zero',{value:Object.freeze({invoke:invoke,app:app,on:on,off:off,commands:commands,windows:windows,updates:updates,dialogs:dialogs,clipboard:clipboard,os:os,credentials:credentials,platform:platform,webviews:webviews,views:views,_complete:complete,_emit:emit}),configurable:false});"
        "})();";
}

static native_sdk_gtk_window_t *native_sdk_window_for_asset_uri(native_sdk_gtk_host_t *host, const char *uri, WebKitWebView *request_web_view, int request_web_view_supported) {
    char *origin = native_sdk_origin_for_uri(uri);
    if (!origin) return NULL;

    if (request_web_view_supported) {
        native_sdk_gtk_window_t *win = native_sdk_window_for_web_view(host, request_web_view);
        if (win && win->asset_root && native_sdk_window_allows_asset_origin(win, origin)) {
            g_free(origin);
            return win;
        }
        g_free(origin);
        return NULL;
    }

    native_sdk_gtk_window_t *public_match = NULL;
    int public_match_count = 0;
    for (int i = 0; i < host->window_count; i++) {
        native_sdk_gtk_window_t *win = &host->windows[i];
        if (!win->asset_root) continue;
        if (native_sdk_strings_equal(win->asset_origin, origin)) {
            g_free(origin);
            return win;
        }
        if (native_sdk_strings_equal(win->bridge_origin, origin)) {
            public_match = win;
            public_match_count += 1;
        }
    }
    if (public_match_count == 1) {
        g_free(origin);
        return public_match;
    }
    g_free(origin);
    return NULL;
}

static char *native_sdk_asset_relative_path(const char *uri, const char *entry) {
    const char *path = strstr(uri, "://");
    path = path ? strchr(path + 3, '/') : NULL;
    if (!path || !path[1]) return g_strdup(entry && entry[0] ? entry : "index.html");
    while (*path == '/') path++;
    const char *path_end = path;
    while (*path_end && *path_end != '?' && *path_end != '#') path_end++;
    if (path_end == path) return g_strdup(entry && entry[0] ? entry : "index.html");
    char *raw = g_strndup(path, (gsize)(path_end - path));
    if (!raw) return NULL;
    char *unescaped = g_uri_unescape_string(raw, NULL);
    g_free(raw);
    if (!unescaped) return NULL;
    if (!native_sdk_path_is_safe(unescaped)) {
        g_free(unescaped);
        return NULL;
    }
    return unescaped;
}

static void native_sdk_fail_scheme_request(WebKitURISchemeRequest *request, GQuark domain, int code, const char *message) {
    GError *error = g_error_new_literal(domain, code, message);
    webkit_uri_scheme_request_finish_error(request, error);
    g_error_free(error);
}

/* A GInputStream over the next `remaining` bytes of a file stream. WebKit
 * reads a scheme response's stream until it ends, whatever length the
 * response declares, so a range has to end the stream. It reads 8 KiB at
 * a time, and GInputStream runs those reads on a worker thread, so the
 * host never holds a whole file and never reads one on the main thread;
 * WebKit buffers what the page has not read yet. */
typedef struct {
    GInputStream parent_instance;
    GInputStream *file;
    guint64 remaining;
} NativeSdkAssetRangeStream;

typedef struct {
    GInputStreamClass parent_class;
} NativeSdkAssetRangeStreamClass;

GType native_sdk_asset_range_stream_get_type(void);
G_DEFINE_TYPE(NativeSdkAssetRangeStream, native_sdk_asset_range_stream, G_TYPE_INPUT_STREAM)

static gssize native_sdk_asset_range_stream_read(GInputStream *stream, void *buffer, gsize count, GCancellable *cancellable, GError **error) {
    NativeSdkAssetRangeStream *self = (NativeSdkAssetRangeStream *)stream;
    if (self->remaining == 0) return 0;
    if (count > self->remaining) count = (gsize)self->remaining;
    const gssize read = g_input_stream_read(self->file, buffer, count, cancellable, error);
    if (read > 0) self->remaining -= (guint64)read;
    return read;
}

static gboolean native_sdk_asset_range_stream_close(GInputStream *stream, GCancellable *cancellable, GError **error) {
    return g_input_stream_close(((NativeSdkAssetRangeStream *)stream)->file, cancellable, error);
}

static void native_sdk_asset_range_stream_finalize(GObject *object) {
    g_clear_object(&((NativeSdkAssetRangeStream *)object)->file);
    G_OBJECT_CLASS(native_sdk_asset_range_stream_parent_class)->finalize(object);
}

static void native_sdk_asset_range_stream_class_init(NativeSdkAssetRangeStreamClass *klass) {
    G_OBJECT_CLASS(klass)->finalize = native_sdk_asset_range_stream_finalize;
    G_INPUT_STREAM_CLASS(klass)->read_fn = native_sdk_asset_range_stream_read;
    G_INPUT_STREAM_CLASS(klass)->close_fn = native_sdk_asset_range_stream_close;
}

static void native_sdk_asset_range_stream_init(NativeSdkAssetRangeStream *self) {
    (void)self;
}

/* Takes `file`, positioned at the range's first byte. */
static GInputStream *native_sdk_asset_range_stream_new(GInputStream *file, guint64 length) {
    NativeSdkAssetRangeStream *stream = g_object_new(native_sdk_asset_range_stream_get_type(), NULL);
    stream->file = file;
    stream->remaining = length;
    return G_INPUT_STREAM(stream);
}

static SoupMessageHeaders *native_sdk_resource_headers(const native_sdk_resource_reply_t *reply) {
    SoupMessageHeaders *headers = soup_message_headers_new(SOUP_MESSAGE_HEADERS_RESPONSE);
    if (reply) {
        for (size_t i = 0; i < reply->count; ++i)
            soup_message_headers_append(headers, reply->headers[i].name, reply->headers[i].value);
    }
    return headers;
}

static void native_sdk_resource_status(WebKitURISchemeRequest *request, int status, const native_sdk_resource_reply_t *reply) {
    GInputStream *body = g_memory_input_stream_new();
    WebKitURISchemeResponse *response = webkit_uri_scheme_response_new(body, 0);
    webkit_uri_scheme_response_set_status(response, (guint)status, NULL);
    SoupMessageHeaders *headers = native_sdk_resource_headers(reply);
    soup_message_headers_append(headers, "Content-Length", "0");
    webkit_uri_scheme_response_set_http_headers(response, headers);
    webkit_uri_scheme_request_finish_with_response(request, response);
    g_object_unref(response);
    g_object_unref(body);
}

static void native_sdk_serve_file(WebKitURISchemeRequest *request, const char *path, const native_sdk_resource_reply_t *reply) {
    if (reply && !g_file_test(path, G_FILE_TEST_IS_REGULAR)) {
        native_sdk_resource_status(request, 404, reply);
        return;
    }
    /* The whole file, one range of it (206), or 416 for a range past its
     * end (src/platform/asset_range.h), streamed from the file. */
    GError *read_error = NULL;
    GFile *file = g_file_new_for_path(path);
    GFileInputStream *input = g_file_read(file, NULL, &read_error);
    g_object_unref(file);
    GFileInfo *info = input ? g_file_input_stream_query_info(input, G_FILE_ATTRIBUTE_STANDARD_SIZE, NULL, &read_error) : NULL;
    if (!info) {
        if (input) g_object_unref(input);
        if (reply) native_sdk_resource_status(request, 404, reply);
        else webkit_uri_scheme_request_finish_error(request, read_error);
        g_error_free(read_error);
        return;
    }
    const goffset size = g_file_info_get_size(info);
    g_object_unref(info);

    SoupMessageHeaders *request_headers = webkit_uri_scheme_request_get_http_headers(request);
    const char *range_header = request_headers ? soup_message_headers_get_one(request_headers, "Range") : NULL;
    const int has_if_range = request_headers && soup_message_headers_get_one(request_headers, "If-Range") != NULL;
    const char *method = webkit_uri_scheme_request_get_http_method(request);
    const int head = method && strcmp(method, "HEAD") == 0;
    const native_sdk_asset_range_t range = native_sdk_asset_range_resolve(range_header, range_header ? strlen(range_header) : 0, has_if_range, size > 0 ? (uint64_t)size : 0, 0);

    GInputStream *body = NULL;
    if (!head && range.length > 0 && (range.start == 0 || g_seekable_seek(G_SEEKABLE(input), (goffset)range.start, G_SEEK_SET, NULL, &read_error))) {
        body = native_sdk_asset_range_stream_new(G_INPUT_STREAM(input), range.length);
        input = NULL;
    } else if (read_error) {
        g_object_unref(input);
        if (reply) native_sdk_resource_status(request, 404, reply);
        else webkit_uri_scheme_request_finish_error(request, read_error);
        g_error_free(read_error);
        return;
    } else {
        g_object_unref(input);
        input = NULL;
        body = g_memory_input_stream_new();
    }

    WebKitURISchemeResponse *response = webkit_uri_scheme_response_new(body, (gint64)range.length);
    webkit_uri_scheme_response_set_status(response, (guint)range.status, NULL);
    const char *type = reply ? reply->type : (range.status == 416 ? "text/plain" : native_sdk_asset_mime_type(path, strlen(path)));
    webkit_uri_scheme_response_set_content_type(response, type);
    /* The response's type alone is not a header the page can read. */
    SoupMessageHeaders *headers = native_sdk_resource_headers(reply);
    char value[NATIVE_SDK_ASSET_CONTENT_RANGE_MAX];
    soup_message_headers_append(headers, "Content-Type", type);
    soup_message_headers_append(headers, "Accept-Ranges", "bytes");
    value[native_sdk_asset_decimal(value, range.length)] = '\0';
    soup_message_headers_append(headers, "Content-Length", value);
    if (native_sdk_asset_content_range(range, value) > 0) soup_message_headers_append(headers, "Content-Range", value);
    webkit_uri_scheme_response_set_http_headers(response, headers);
    webkit_uri_scheme_request_finish_with_response(request, response);
    g_object_unref(response);
    g_object_unref(body);
}

typedef struct {
    uint64_t token;
    native_sdk_resource_deliver_fn deliver;
} NativeSdkResourceWake;

static gboolean native_sdk_deliver_resource(gpointer data) {
    NativeSdkResourceWake *wake = data;
    wake->deliver(wake->token);
    return G_SOURCE_REMOVE;
}

static int native_sdk_post_resource(void *host, uint64_t token, native_sdk_resource_deliver_fn deliver) {
    (void)host;
    NativeSdkResourceWake *wake = g_new(NativeSdkResourceWake, 1);
    *wake = (NativeSdkResourceWake){token, deliver};
    return g_idle_add_full(G_PRIORITY_DEFAULT, native_sdk_deliver_resource, wake, g_free) != 0;
}

/* WebKitWebContext owns the request until completion or stop. A strong
 * reference here would hide cancellation, especially on versions where
 * we cannot identify the initiating view. */
typedef struct {
    const native_sdk_resource_router_t *router;
    WebKitURISchemeRequest *request;
} NativeSdkResourceTask;

static void native_sdk_resource_stopped(gpointer data, GObject *object) {
    (void)object;
    NativeSdkResourceTask *task = data;
    task->request = NULL;
    task->router->cancel(task->router, NULL, task);
}

static void native_sdk_finish_resource(void *view, void *context, const native_sdk_resource_reply_t *reply) {
    (void)view;
    NativeSdkResourceTask *task = context;
    WebKitURISchemeRequest *request = task->request;
    if (request) {
        g_object_ref(request);
        g_object_weak_unref(G_OBJECT(request), native_sdk_resource_stopped, task);
        if (!reply) native_sdk_fail_scheme_request(request, G_IO_ERROR, G_IO_ERROR_CANCELLED, "View closed");
        else if (reply->path) native_sdk_serve_file(request, reply->path, reply);
        else native_sdk_resource_status(request, reply->status, reply);
        g_object_unref(request);
    }
    g_free(task);
}

static void native_sdk_collect_resource_header(const char *name, const char *value, gpointer data) {
    native_sdk_resource_header_t header = { name, value };
    g_array_append_val((GArray *)data, header);
}

static void native_sdk_begin_resource(native_sdk_gtk_host_t *host, WebKitURISchemeRequest *request, WebKitWebView *view, const char *path_query) {
    native_sdk_gtk_window_t *win = native_sdk_window_for_web_view(host, view);
    const char *label = NULL;
    if (win) {
        if (view == win->web_view) label = "main";
        for (int i = 0; i < win->webview_count; ++i) {
            if (view == win->webviews[i].web_view) label = win->webviews[i].label;
        }
    }
    GArray *pairs = g_array_new(FALSE, FALSE, sizeof(native_sdk_resource_header_t));
    SoupMessageHeaders *headers = webkit_uri_scheme_request_get_http_headers(request);
    if (headers) soup_message_headers_foreach(headers, native_sdk_collect_resource_header, pairs);
    const char *method = webkit_uri_scheme_request_get_http_method(request);
    native_sdk_resource_request_t raw = {win ? win->id : 0, label, method ? method : "", path_query,
                                         (const native_sdk_resource_header_t *)pairs->data, pairs->len};
    NativeSdkResourceTask *task = g_new(NativeSdkResourceTask, 1);
    *task = (NativeSdkResourceTask){host->resources, request};
    g_object_weak_ref(G_OBJECT(request), native_sdk_resource_stopped, task);
    host->resources->begin(host->resources, view, task, &raw, native_sdk_post_resource, native_sdk_finish_resource);
    g_array_unref(pairs);
}

static void native_sdk_asset_scheme_request(WebKitURISchemeRequest *request, gpointer data) {
    native_sdk_gtk_host_t *host = data;
    const char *uri = webkit_uri_scheme_request_get_uri(request);
    int request_web_view_supported = native_sdk_request_web_view_supported();
    WebKitWebView *request_web_view = request_web_view_supported ? native_sdk_request_web_view(request) : NULL;
    native_sdk_gtk_window_t *win = native_sdk_window_for_asset_uri(host, uri, request_web_view, request_web_view_supported);
    const native_sdk_resource_router_t *router = host->resources;
    if (router) {
        const char *path_query = native_sdk_resource_path(router, uri, "zero://app");
        if (!path_query && win) path_query = native_sdk_resource_path(router, uri, win->asset_origin);
        if (!path_query && win) path_query = native_sdk_resource_path(router, uri, win->bridge_origin);
        if (path_query) {
            native_sdk_begin_resource(host, request, request_web_view, path_query);
            return;
        }
    }
    if (!win || !win->asset_root) {
        native_sdk_fail_scheme_request(request, G_IO_ERROR, G_IO_ERROR_NOT_FOUND, "No asset root is configured");
        return;
    }

    char *relative = native_sdk_asset_relative_path(uri, win->asset_entry);
    if (!relative) {
        native_sdk_fail_scheme_request(request, G_IO_ERROR, G_IO_ERROR_INVALID_FILENAME, "Unsafe asset path");
        return;
    }

    char *path = g_build_filename(win->asset_root, relative, NULL);
    if (!g_file_test(path, G_FILE_TEST_EXISTS) || g_file_test(path, G_FILE_TEST_IS_DIR)) {
        if (win->spa_fallback) {
            g_free(path);
            path = g_build_filename(win->asset_root, win->asset_entry && win->asset_entry[0] ? win->asset_entry : "index.html", NULL);
        }
    }

    native_sdk_serve_file(request, path, NULL);
    g_free(path);
    g_free(relative);
}
#endif /* NATIVE_SDK_HAS_WEBKITGTK */

static native_sdk_gtk_window_t *native_sdk_find_window(native_sdk_gtk_host_t *host, uint64_t id) {
    for (int i = 0; i < host->window_count; i++) {
        if (host->windows[i].id == id && host->windows[i].gtk_window) return &host->windows[i];
    }
    return NULL;
}

static native_sdk_gtk_webview_t *native_sdk_find_webview(native_sdk_gtk_window_t *win, const char *label) {
    if (!win || !label) return NULL;
    for (int i = 0; i < win->webview_count; i++) {
        if (win->webviews[i].label && strcmp(win->webviews[i].label, label) == 0) return &win->webviews[i];
    }
    return NULL;
}

static void native_sdk_emit(native_sdk_gtk_host_t *host, native_sdk_gtk_event_t event) {
    if (host->callback) host->callback(host->callback_context, &event);
}

static void native_sdk_append_file_path(GString *paths, GFile *file) {
    if (!paths || !file) return;
    char *path = g_file_get_path(file);
    if (!path || path[0] == '\0') {
        g_free(path);
        return;
    }
    if (paths->len > 0) g_string_append_c(paths, '\0');
    g_string_append(paths, path);
    g_free(path);
}

static gboolean native_sdk_emit_file_drop(native_sdk_gtk_window_t *win, const char *paths, size_t paths_len) {
    if (!win || !win->host || !paths || paths_len == 0) return FALSE;
    native_sdk_emit(win->host, (native_sdk_gtk_event_t){
        .kind = NATIVE_SDK_GTK_EVENT_FILES_DROPPED,
        .window_id = win->id,
        .drop_paths = paths,
        .drop_paths_len = paths_len,
    });
    return TRUE;
}

static gboolean native_sdk_on_file_drop(GtkDropTarget *target, const GValue *value, double x, double y, gpointer data) {
    (void)target;
    (void)x;
    (void)y;
    native_sdk_gtk_window_t *win = data;
    if (!win || !value) return FALSE;

    GString *paths = g_string_new(NULL);
    if (!paths) return FALSE;
    if (G_VALUE_HOLDS(value, G_TYPE_FILE)) {
        native_sdk_append_file_path(paths, G_FILE(g_value_get_object(value)));
    }
#ifdef GDK_TYPE_FILE_LIST
    else if (G_VALUE_HOLDS(value, GDK_TYPE_FILE_LIST)) {
        GdkFileList *file_list = g_value_get_boxed(value);
        if (file_list) {
            GSList *files = gdk_file_list_get_files(file_list);
            for (GSList *item = files; item; item = item->next) {
                native_sdk_append_file_path(paths, G_FILE(item->data));
            }
            g_slist_free(files);
        }
    }
#endif

    gboolean handled = native_sdk_emit_file_drop(win, paths->str, paths->len);
    g_string_free(paths, TRUE);
    return handled;
}

static void native_sdk_install_file_drop_target(native_sdk_gtk_window_t *win) {
    if (!win || !win->root_box) return;
    GtkDropTarget *target = gtk_drop_target_new(G_TYPE_FILE, GDK_ACTION_COPY);
    if (!target) return;
#ifdef GDK_TYPE_FILE_LIST
    GType drop_types[] = { G_TYPE_FILE, GDK_TYPE_FILE_LIST };
    gtk_drop_target_set_gtypes(target, drop_types, G_N_ELEMENTS(drop_types));
#endif
    g_signal_connect(target, "drop", G_CALLBACK(native_sdk_on_file_drop), win);
    gtk_widget_add_controller(win->root_box, GTK_EVENT_CONTROLLER(target));
}

static uint64_t native_sdk_active_window_id(native_sdk_gtk_host_t *host) {
    if (!host) return 1;
    GtkWindow *active = host->app ? gtk_application_get_active_window(host->app) : NULL;
    if (active) {
        for (int i = 0; i < host->window_count; i++) {
            if (host->windows[i].gtk_window == active) return host->windows[i].id;
        }
    }
    for (int i = 0; i < host->window_count; i++) {
        if (host->windows[i].gtk_window) return host->windows[i].id;
    }
    return 1;
}

static void native_sdk_menu_action_activate(GSimpleAction *action, GVariant *parameter, gpointer data) {
    (void)action;
    (void)parameter;
    native_sdk_gtk_menu_action_t *menu_action = data;
    if (!menu_action || !menu_action->host || !menu_action->command || !menu_action->command[0]) return;
    native_sdk_emit(menu_action->host, (native_sdk_gtk_event_t){
        .kind = NATIVE_SDK_GTK_EVENT_MENU_COMMAND,
        .window_id = native_sdk_active_window_id(menu_action->host),
        .command_name = menu_action->command,
        .command_name_len = strlen(menu_action->command),
    });
}

static void native_sdk_apply_menu_model_to_window(native_sdk_gtk_host_t *host, native_sdk_gtk_window_t *win) {
    if (!host || !win || !win->menu_bar) return;
    gtk_popover_menu_bar_set_menu_model(GTK_POPOVER_MENU_BAR(win->menu_bar), host->menu_model);
    gtk_widget_set_visible(win->menu_bar, host->menu_model != NULL);
}

static const char *native_sdk_accel_key_name(const char *key) {
    if (!key || !key[0]) return "";
    if (strcmp(key, "escape") == 0) return "Escape";
    if (strcmp(key, "enter") == 0) return "Return";
    if (strcmp(key, "tab") == 0) return "Tab";
    if (strcmp(key, "space") == 0) return "space";
    if (strcmp(key, "backspace") == 0) return "BackSpace";
    if (strcmp(key, "arrowleft") == 0) return "Left";
    if (strcmp(key, "arrowright") == 0) return "Right";
    if (strcmp(key, "arrowup") == 0) return "Up";
    if (strcmp(key, "arrowdown") == 0) return "Down";
    if (strcmp(key, "delete") == 0) return "Delete";
    if (strcmp(key, "home") == 0) return "Home";
    if (strcmp(key, "end") == 0) return "End";
    if (strcmp(key, "pageup") == 0) return "Page_Up";
    if (strcmp(key, "pagedown") == 0) return "Page_Down";
    if (strcmp(key, "insert") == 0) return "Insert";
    if (strcmp(key, "f1") == 0) return "F1";
    if (strcmp(key, "f2") == 0) return "F2";
    if (strcmp(key, "f3") == 0) return "F3";
    if (strcmp(key, "f4") == 0) return "F4";
    if (strcmp(key, "f5") == 0) return "F5";
    if (strcmp(key, "f6") == 0) return "F6";
    if (strcmp(key, "f7") == 0) return "F7";
    if (strcmp(key, "f8") == 0) return "F8";
    if (strcmp(key, "f9") == 0) return "F9";
    if (strcmp(key, "f10") == 0) return "F10";
    if (strcmp(key, "f11") == 0) return "F11";
    if (strcmp(key, "f12") == 0) return "F12";
    return key;
}

static char *native_sdk_menu_accel(const char *key, uint32_t modifiers) {
    if (!key || !key[0]) return NULL;
    GString *accel = g_string_new("");
    if ((modifiers & NATIVE_SDK_SHORTCUT_MODIFIER_PRIMARY) != 0 || (modifiers & NATIVE_SDK_SHORTCUT_MODIFIER_CONTROL) != 0) g_string_append(accel, "<Control>");
    if ((modifiers & NATIVE_SDK_SHORTCUT_MODIFIER_COMMAND) != 0) g_string_append(accel, "<Super>");
    if ((modifiers & NATIVE_SDK_SHORTCUT_MODIFIER_OPTION) != 0) g_string_append(accel, "<Alt>");
    if ((modifiers & NATIVE_SDK_SHORTCUT_MODIFIER_SHIFT) != 0) g_string_append(accel, "<Shift>");
    g_string_append(accel, native_sdk_accel_key_name(key));
    return g_string_free(accel, FALSE);
}

static void native_sdk_append_menu_section(GMenu *menu, GMenu **section) {
    if (!menu || !section || !*section) return;
    if (g_menu_model_get_n_items(G_MENU_MODEL(*section)) > 0) {
        g_menu_append_section(menu, NULL, G_MENU_MODEL(*section));
    }
    g_object_unref(*section);
    *section = g_menu_new();
}

static int native_sdk_any_window_active(native_sdk_gtk_host_t *host) {
    if (!host) return 0;
    for (int i = 0; i < host->window_count; i++) {
        native_sdk_gtk_window_t *win = &host->windows[i];
        if (win->gtk_window && gtk_window_is_active(win->gtk_window)) return 1;
    }
    return 0;
}

static void native_sdk_emit_app_active_if_changed(native_sdk_gtk_host_t *host) {
    if (!host) return;
    int active = native_sdk_any_window_active(host);
    if (host->app_active == active) return;
    host->app_active = active;
    native_sdk_emit(host, (native_sdk_gtk_event_t){
        .kind = active ? NATIVE_SDK_GTK_EVENT_APP_ACTIVATED : NATIVE_SDK_GTK_EVENT_APP_DEACTIVATED,
    });
}

/* Current window content size, falling back to the pending default size
 * while the widget is not yet allocated. `notify::default-width` fires
 * before the first allocation, and reporting that transient 0x0 as truth
 * would poison the runtime's window bounds right when startup shell
 * layout runs (hosts with synchronous window creation always report the
 * real initial frame). */
static void native_sdk_window_content_size(native_sdk_gtk_window_t *win, int *out_width, int *out_height) {
    /* The area the runtime lays views into is the window CHILD's
     * allocation: on hidden-titlebar (client-side decorated) windows
     * the header bar owns the top band and the child sits below it, so
     * the window widget's own height would over-report by the bar.
     * Standard windows allocate the child the full widget, so the two
     * reads agree there. */
    int w = win->root_box ? gtk_widget_get_width(win->root_box) : 0;
    int h = win->root_box ? gtk_widget_get_height(win->root_box) : 0;
    if (w <= 0 || h <= 0) {
        w = gtk_widget_get_width(GTK_WIDGET(win->gtk_window));
        h = gtk_widget_get_height(GTK_WIDGET(win->gtk_window));
    }
    if (w <= 0 || h <= 0) {
        /* The default size is the whole window's: its content is what
         * is left inside the measured chrome. */
        int default_w = 0, default_h = 0;
        gtk_window_get_default_size(win->gtk_window, &default_w, &default_h);
        if (w <= 0) w = default_w - win->chrome_width;
        if (h <= 0) h = default_h - win->chrome_height;
    }
    *out_width = w;
    *out_height = h;
}

/* Appearance from the toolkit settings: the application dark preference
 * (or a theme whose name says dark), disabled animations as the reduce-
 * motion signal, and a high-contrast theme name. Emitted once after
 * START and again whenever any of those settings change. */
static void native_sdk_emit_appearance(native_sdk_gtk_host_t *host) {
    GtkSettings *settings = gtk_settings_get_default();
    if (!settings) return;
    gboolean prefer_dark = FALSE;
    gboolean enable_animations = TRUE;
    char *theme_name = NULL;
    g_object_get(settings,
                 "gtk-application-prefer-dark-theme", &prefer_dark,
                 "gtk-enable-animations", &enable_animations,
                 "gtk-theme-name", &theme_name,
                 NULL);
    int dark = prefer_dark ? 1 : 0;
    int high_contrast = 0;
    if (theme_name) {
        char *lower = g_ascii_strdown(theme_name, -1);
        if (strstr(lower, "dark")) dark = 1;
        if (strstr(lower, "highcontrast") || strstr(lower, "high-contrast")) high_contrast = 1;
        g_free(lower);
        g_free(theme_name);
    }
    native_sdk_emit(host, (native_sdk_gtk_event_t){
        .kind = NATIVE_SDK_GTK_EVENT_APPEARANCE,
        .color_scheme = dark,
        .reduce_motion = enable_animations ? 0 : 1,
        .high_contrast = high_contrast,
    });
}

static void native_sdk_on_appearance_setting_changed(GObject *settings, GParamSpec *pspec, gpointer data) {
    (void)settings;
    (void)pspec;
    native_sdk_emit_appearance((native_sdk_gtk_host_t *)data);
}

/* The user moved the window buttons (the gtk-decoration-layout
 * setting): the header-bar control clusters re-fill on the next layout
 * pass, so nudge every hidden-titlebar canvas with its current
 * geometry once idle — the runtime re-queries window chrome on every
 * canvas resize event and dispatches to the app only when the geometry
 * actually changed. Low priority so the nudge lands after the bar has
 * re-laid out. */
static gboolean native_sdk_nudge_chrome_requery(gpointer data) {
    native_sdk_gtk_host_t *host = data;
    for (int i = 0; i < host->window_count; i++) {
        native_sdk_gtk_window_t *win = &host->windows[i];
        if (!win->gtk_window || !win->header_bar) continue;
        for (int v = 0; v < NATIVE_SDK_MAX_NATIVE_VIEWS; v++) {
            native_sdk_gtk_native_view_t *view = &win->native_views[v];
            if (!view->label || view->kind != NATIVE_SDK_GTK_VIEW_GPU_SURFACE) continue;
            if (view->gpu_emitted_width <= 0 || view->gpu_emitted_height <= 0) continue;
            native_sdk_emit(host, (native_sdk_gtk_event_t){
                .kind = NATIVE_SDK_GTK_EVENT_GPU_SURFACE_RESIZE,
                .window_id = win->id,
                .view_label = view->label,
                .view_label_len = strlen(view->label),
                .x = view->x,
                .y = view->y,
                .width = view->gpu_emitted_width,
                .height = view->gpu_emitted_height,
                .scale = view->gpu_emitted_scale,
                .timestamp_ns = native_sdk_gpu_timestamp_ns(),
            });
        }
    }
    return G_SOURCE_REMOVE;
}

static void native_sdk_on_decoration_layout_changed(GObject *settings, GParamSpec *pspec, gpointer data) {
    (void)settings;
    (void)pspec;
    g_idle_add_full(G_PRIORITY_LOW, native_sdk_nudge_chrome_requery, data, NULL);
}

static void native_sdk_on_header_bar_mapped(GtkWidget *widget, gpointer data) {
    (void)widget;
    g_idle_add_full(G_PRIORITY_LOW, native_sdk_nudge_chrome_requery, data, NULL);
}

static void native_sdk_watch_appearance(native_sdk_gtk_host_t *host) {
    GtkSettings *settings = gtk_settings_get_default();
    if (!settings) return;
    g_signal_connect(settings, "notify::gtk-application-prefer-dark-theme", G_CALLBACK(native_sdk_on_appearance_setting_changed), host);
    g_signal_connect(settings, "notify::gtk-theme-name", G_CALLBACK(native_sdk_on_appearance_setting_changed), host);
    g_signal_connect(settings, "notify::gtk-enable-animations", G_CALLBACK(native_sdk_on_appearance_setting_changed), host);
    g_signal_connect(settings, "notify::gtk-decoration-layout", G_CALLBACK(native_sdk_on_decoration_layout_changed), host);
}

static void native_sdk_emit_window_frame(native_sdk_gtk_host_t *host, native_sdk_gtk_window_t *win, int open) {
    if (!win || !win->gtk_window) return;
    int w = 0, h = 0;
    native_sdk_window_content_size(win, &w, &h);
    GdkSurface *surface = gtk_native_get_surface(GTK_NATIVE(win->gtk_window));
    double scale = surface ? gdk_surface_get_scale_factor(surface) : 1.0;
    int focused = gtk_window_is_active(win->gtk_window) ? 1 : 0;
    native_sdk_emit(host, (native_sdk_gtk_event_t){
        .kind = NATIVE_SDK_GTK_EVENT_WINDOW_FRAME,
        .window_id = win->id,
        .x = win->x, .y = win->y,
        .width = (double)w, .height = (double)h,
        .scale = scale,
        .open = open,
        .focused = focused,
        .hidden = open ? win->policy_hidden : 0,
        /* Live, like the rest of the event (the placement cache holds
         * the persisted mode). True from the moment a maximized open
         * asks for it, before the window is mapped, so the first events
         * agree with what createWindow reported. */
        .maximized = gtk_window_is_maximized(win->gtk_window) ? 1 : 0,
        .label = win->label ? win->label : "",
        .label_len = win->label ? strlen(win->label) : 0,
        .title = win->title ? win->title : "",
        .title_len = win->title ? strlen(win->title) : 0,
    });
}

static void native_sdk_emit_resize(native_sdk_gtk_host_t *host, native_sdk_gtk_window_t *win) {
    if (!win || !win->gtk_window) return;
    int w = 0, h = 0;
    native_sdk_window_content_size(win, &w, &h);
    GdkSurface *surface = gtk_native_get_surface(GTK_NATIVE(win->gtk_window));
    double scale = surface ? gdk_surface_get_scale_factor(surface) : 1.0;
    native_sdk_emit(host, (native_sdk_gtk_event_t){
        .kind = NATIVE_SDK_GTK_EVENT_RESIZE,
        .window_id = win->id,
        .width = (double)w, .height = (double)h,
        .scale = scale,
    });
}

/* ------------------------------------------------------------------------
 * Window placement (see native_sdk_gtk_placement_t). */

static native_sdk_gtk_placement_t *native_sdk_find_placement(native_sdk_gtk_host_t *host, uint64_t id) {
    for (int i = 0; i < host->placement_count; i++) {
        if (host->placements[i].id == id) return &host->placements[i];
    }
    return NULL;
}

/* Replace a window's cached placement; returns whether the answer
 * changed. A full cache first drops its oldest entry for a window that
 * is no longer open: at most NATIVE_SDK_MAX_WINDOWS are open at once,
 * and a closed window's entry is only asked for by its own close event,
 * which comes before. */
static int native_sdk_store_placement(native_sdk_gtk_host_t *host, const native_sdk_gtk_placement_t *next) {
    native_sdk_gtk_placement_t *entry = native_sdk_find_placement(host, next->id);
    if (entry) {
        if (entry->x == next->x && entry->y == next->y && entry->width == next->width &&
            entry->height == next->height && entry->maximized == next->maximized) {
            return 0;
        }
        *entry = *next;
        return 1;
    }
    if (host->placement_count == NATIVE_SDK_MAX_PLACEMENTS) {
        int victim = 0;
        for (int i = 0; i < host->placement_count; i++) {
            if (!native_sdk_find_window(host, host->placements[i].id)) {
                victim = i;
                break;
            }
        }
        memmove(&host->placements[victim], &host->placements[victim + 1],
                (size_t)(host->placement_count - victim - 1) * sizeof(host->placements[0]));
        host->placement_count--;
    }
    host->placements[host->placement_count++] = *next;
    return 1;
}

/* The window's titlebar, whichever one GtkWindow lays out: the hidden
 * styles' own header bar, or the default decoration GTK adds at realize
 * to a client-side decorated standard window (Wayland compositors
 * without server-side decorations). GTK gives both the "titlebar" style
 * class; the window's other child is the content. */
static GtkWidget *native_sdk_window_titlebar(native_sdk_gtk_window_t *win) {
    for (GtkWidget *child = gtk_widget_get_first_child(GTK_WIDGET(win->gtk_window)); child; child = gtk_widget_get_next_sibling(child)) {
        if (child == win->root_box || !gtk_widget_has_css_class(child, "titlebar")) continue;
        if (gtk_widget_get_visible(child) && gtk_widget_get_child_visible(child)) return child;
    }
    return NULL;
}

/* What the window's default size adds around its content (root_box), in
 * the normal state, from the measurements GtkWindow sizes itself with:
 * its minimum is its own frame (CSS border and padding — the solid-csd
 * frame of an uncomposited X11 desktop) around the titlebar stacked on
 * the content, and the titlebar is allocated its natural height for the
 * content width. GTK's default size is the size of the whole window, so
 * passing the requested CONTENT size there would open every
 * client-side decorated window short by its titlebar (and narrow by its
 * frame). Measured on the realized window before it is first mapped,
 * in the normal state the conversions are about. */
static void native_sdk_window_measure_chrome(native_sdk_gtk_window_t *win, int content_width) {
    GtkWidget *window = GTK_WIDGET(win->gtk_window);
    GtkWidget *titlebar = native_sdk_window_titlebar(win);
    int window_min_width = 0, window_min_height = 0;
    int content_min_width = 0, content_min_height = 0;
    int titlebar_min_width = 0, titlebar_min_height = 0, titlebar_height = 0;
    gtk_widget_measure(window, GTK_ORIENTATION_HORIZONTAL, -1, &window_min_width, NULL, NULL, NULL);
    gtk_widget_measure(window, GTK_ORIENTATION_VERTICAL, -1, &window_min_height, NULL, NULL, NULL);
    gtk_widget_measure(win->root_box, GTK_ORIENTATION_HORIZONTAL, -1, &content_min_width, NULL, NULL, NULL);
    gtk_widget_measure(win->root_box, GTK_ORIENTATION_VERTICAL, -1, &content_min_height, NULL, NULL, NULL);
    if (titlebar) {
        gtk_widget_measure(titlebar, GTK_ORIENTATION_HORIZONTAL, -1, &titlebar_min_width, NULL, NULL, NULL);
        gtk_widget_measure(titlebar, GTK_ORIENTATION_VERTICAL, -1, &titlebar_min_height, NULL, NULL, NULL);
        gtk_widget_measure(titlebar, GTK_ORIENTATION_VERTICAL, content_width, NULL, &titlebar_height, NULL, NULL);
    }
    const int frame_width = window_min_width - MAX(titlebar_min_width, content_min_width);
    const int frame_height = window_min_height - titlebar_min_height - content_min_height;
    win->chrome_width = MAX(frame_width, 0);
    win->chrome_height = MAX(frame_height, 0) + titlebar_height;
}

/* A settle point: read the window's placement from GTK into the cache,
 * folding in a pending default-size settle. Returns whether the cached
 * answer changed. */
static int native_sdk_settle_window_placement(native_sdk_gtk_window_t *win) {
    if (!win || !win->gtk_window) return 0;
    if (win->placement_settle_source) {
        g_source_remove(win->placement_settle_source);
        win->placement_settle_source = 0;
    }
    int default_width = 0, default_height = 0;
    gtk_window_get_default_size(win->gtk_window, &default_width, &default_height);
    const int width = default_width - win->chrome_width;
    const int height = default_height - win->chrome_height;
    if (width <= 0 || height <= 0) return 0;
    const native_sdk_gtk_placement_t next = {
        .id = win->id,
        .x = win->x,
        .y = win->y,
        .width = (double)width,
        .height = (double)height,
        .maximized = gtk_window_is_maximized(win->gtk_window) ? 1 : 0,
    };
    return native_sdk_store_placement(win->host, &next);
}

static gboolean native_sdk_placement_settle_timeout(gpointer data) {
    native_sdk_gtk_window_t *win = data;
    win->placement_settle_source = 0;
    if (native_sdk_settle_window_placement(win)) native_sdk_emit_window_frame(win->host, win, 1);
    return G_SOURCE_REMOVE;
}

/* A default-size change: settle once it has held, restarting the wait on
 * every further change (see native_sdk_gtk_placement_t). */
static void native_sdk_schedule_placement_settle(native_sdk_gtk_window_t *win) {
    /* A notify from a GtkWindow whose slot its close already cleared:
     * nothing to settle, and no timer may outlive the slot. */
    if (!win->gtk_window) return;
    if (win->placement_settle_source) g_source_remove(win->placement_settle_source);
    win->placement_settle_source = g_timeout_add(NATIVE_SDK_PLACEMENT_SETTLE_MS, native_sdk_placement_settle_timeout, win);
}

/* Quit: settle every open window now, so a resize still inside its
 * settle wait reaches the store through the frame event this emits
 * before the shutdown. */
static void native_sdk_settle_all_window_placements(native_sdk_gtk_host_t *host) {
    for (int i = 0; i < host->window_count; i++) {
        native_sdk_gtk_window_t *win = &host->windows[i];
        if (win->gtk_window && native_sdk_settle_window_placement(win)) native_sdk_emit_window_frame(host, win, 1);
    }
}

static const char *native_sdk_shortcut_key_for_keyval(guint keyval, char *buffer, size_t buffer_len, int *uses_implicit_shift) {
    if (!buffer || buffer_len < 2) return "";
    guint lower = gdk_keyval_to_lower(keyval);
    switch (lower) {
        case '!': lower = '1'; if (uses_implicit_shift) *uses_implicit_shift = 1; break;
        case '@': lower = '2'; if (uses_implicit_shift) *uses_implicit_shift = 1; break;
        case '#': lower = '3'; if (uses_implicit_shift) *uses_implicit_shift = 1; break;
        case '$': lower = '4'; if (uses_implicit_shift) *uses_implicit_shift = 1; break;
        case '%': lower = '5'; if (uses_implicit_shift) *uses_implicit_shift = 1; break;
        case '^': lower = '6'; if (uses_implicit_shift) *uses_implicit_shift = 1; break;
        case '&': lower = '7'; if (uses_implicit_shift) *uses_implicit_shift = 1; break;
        case '*': lower = '8'; if (uses_implicit_shift) *uses_implicit_shift = 1; break;
        case '(': lower = '9'; if (uses_implicit_shift) *uses_implicit_shift = 1; break;
        case ')': lower = '0'; if (uses_implicit_shift) *uses_implicit_shift = 1; break;
        case '+': lower = '='; if (uses_implicit_shift) *uses_implicit_shift = 1; break;
        case '_': lower = '-'; if (uses_implicit_shift) *uses_implicit_shift = 1; break;
        case '<': lower = ','; if (uses_implicit_shift) *uses_implicit_shift = 1; break;
        case '>': lower = '.'; if (uses_implicit_shift) *uses_implicit_shift = 1; break;
        case '?': lower = '/'; if (uses_implicit_shift) *uses_implicit_shift = 1; break;
        case ':': lower = ';'; if (uses_implicit_shift) *uses_implicit_shift = 1; break;
        case '"': lower = '\''; if (uses_implicit_shift) *uses_implicit_shift = 1; break;
        case '{': lower = '['; if (uses_implicit_shift) *uses_implicit_shift = 1; break;
        case '}': lower = ']'; if (uses_implicit_shift) *uses_implicit_shift = 1; break;
        case '|': lower = '\\'; if (uses_implicit_shift) *uses_implicit_shift = 1; break;
        case '~': lower = '`'; if (uses_implicit_shift) *uses_implicit_shift = 1; break;
        default: break;
    }
    if ((lower >= 'a' && lower <= 'z') || (lower >= '0' && lower <= '9') ||
        lower == '=' || lower == '-' || lower == ',' ||
        lower == '.' || lower == '/' || lower == ';' || lower == '\'' ||
        lower == '[' || lower == ']' || lower == '\\' || lower == '`') {
        buffer[0] = (char)lower;
        buffer[1] = '\0';
        return buffer;
    }
    switch (keyval) {
        case GDK_KEY_Escape: return "escape";
        case GDK_KEY_Return:
        case GDK_KEY_KP_Enter: return "enter";
        case GDK_KEY_Tab:
        case GDK_KEY_ISO_Left_Tab: return "tab";
        case GDK_KEY_space: return "space";
        case GDK_KEY_BackSpace: return "backspace";
        case GDK_KEY_Left: return "arrowleft";
        case GDK_KEY_Right: return "arrowright";
        case GDK_KEY_Up: return "arrowup";
        case GDK_KEY_Down: return "arrowdown";
        case GDK_KEY_Delete:
        case GDK_KEY_KP_Delete: return "delete";
        case GDK_KEY_Home:
        case GDK_KEY_KP_Home: return "home";
        case GDK_KEY_End:
        case GDK_KEY_KP_End: return "end";
        case GDK_KEY_Page_Up:
        case GDK_KEY_KP_Page_Up: return "pageup";
        case GDK_KEY_Page_Down:
        case GDK_KEY_KP_Page_Down: return "pagedown";
        case GDK_KEY_Insert:
        case GDK_KEY_KP_Insert: return "insert";
        case GDK_KEY_F1: return "f1";
        case GDK_KEY_F2: return "f2";
        case GDK_KEY_F3: return "f3";
        case GDK_KEY_F4: return "f4";
        case GDK_KEY_F5: return "f5";
        case GDK_KEY_F6: return "f6";
        case GDK_KEY_F7: return "f7";
        case GDK_KEY_F8: return "f8";
        case GDK_KEY_F9: return "f9";
        case GDK_KEY_F10: return "f10";
        case GDK_KEY_F11: return "f11";
        case GDK_KEY_F12: return "f12";
        default: return "";
    }
}

static int native_sdk_shortcut_modifiers_match(uint32_t shortcut_modifiers, GdkModifierType event_modifiers, int allow_implicit_shift) {
    int needs_control = (shortcut_modifiers & NATIVE_SDK_SHORTCUT_MODIFIER_CONTROL) != 0 ||
        (shortcut_modifiers & NATIVE_SDK_SHORTCUT_MODIFIER_PRIMARY) != 0;
    int needs_option = (shortcut_modifiers & NATIVE_SDK_SHORTCUT_MODIFIER_OPTION) != 0;
    int needs_shift = (shortcut_modifiers & NATIVE_SDK_SHORTCUT_MODIFIER_SHIFT) != 0;
    int needs_command = (shortcut_modifiers & NATIVE_SDK_SHORTCUT_MODIFIER_COMMAND) != 0;
    int has_control = (event_modifiers & GDK_CONTROL_MASK) != 0;
    int has_option = (event_modifiers & GDK_ALT_MASK) != 0;
    int has_shift = (event_modifiers & GDK_SHIFT_MASK) != 0;
    int has_command = ((event_modifiers & GDK_META_MASK) != 0) || ((event_modifiers & GDK_SUPER_MASK) != 0);
    int shift_matches = needs_shift ? has_shift : (!has_shift || allow_implicit_shift);
    return has_control == needs_control &&
        has_option == needs_option &&
        shift_matches &&
        has_command == needs_command;
}

#if NATIVE_SDK_HAS_WEBKITGTK
static gboolean native_sdk_webview_zoom_key(native_sdk_gtk_window_t *win, guint keyval, GdkModifierType state);
#endif

/* The WebView zoom keys, where this build has WebViews. */
static gboolean native_sdk_window_zoom_key(native_sdk_gtk_window_t *win, guint keyval, GdkModifierType state) {
#if NATIVE_SDK_HAS_WEBKITGTK
    return native_sdk_webview_zoom_key(win, keyval, state);
#else
    (void)win;
    (void)keyval;
    (void)state;
    return FALSE;
#endif
}

static gboolean on_shortcut_key_pressed(GtkEventControllerKey *controller, guint keyval, guint keycode, GdkModifierType state, gpointer data) {
    (void)controller;
    (void)keycode;
    native_sdk_gtk_window_t *win = data;
    native_sdk_gtk_host_t *host = win ? win->host : NULL;
    if (!host) return FALSE;
    if (host->shortcut_count == 0) return native_sdk_window_zoom_key(win, keyval, state);
    char key_buffer[32];
    int uses_implicit_shift = 0;
    const char *key = native_sdk_shortcut_key_for_keyval(keyval, key_buffer, sizeof(key_buffer), &uses_implicit_shift);
    if (!key || !key[0]) return native_sdk_window_zoom_key(win, keyval, state);
    int pass_count = uses_implicit_shift ? 2 : 1;
    for (int pass = 0; pass < pass_count; pass++) {
        int allow_implicit_shift = pass == 1;
        for (int i = 0; i < host->shortcut_count; i++) {
            native_sdk_gtk_shortcut_t *shortcut = &host->shortcuts[i];
            if (!shortcut->id || !shortcut->key || strcmp(shortcut->key, key) != 0) continue;
            if (!native_sdk_shortcut_modifiers_match(shortcut->modifiers, state, allow_implicit_shift)) continue;
            native_sdk_emit(host, (native_sdk_gtk_event_t){
                .kind = NATIVE_SDK_GTK_EVENT_SHORTCUT,
                .window_id = win->id,
                .shortcut_id = shortcut->id,
                .shortcut_id_len = strlen(shortcut->id),
                .shortcut_key = shortcut->key,
                .shortcut_key_len = strlen(shortcut->key),
                .shortcut_modifiers = shortcut->modifiers,
            });
            return TRUE;
        }
    }
    /* An app shortcut on the same keys wins; then the WebView zoom keys. */
    return native_sdk_window_zoom_key(win, keyval, state);
}

static gboolean native_sdk_frame_tick(gpointer data) {
    native_sdk_gtk_host_t *host = data;
    /* GTK only reports the window's real allocation after mapping (and never
     * re-fires notify::default-width for it), so poll for allocation/scale
     * changes here and re-emit resize + window frame events; shell layout
     * depends on a non-zero surface size. */
    for (int i = 0; i < host->window_count; i++) {
        native_sdk_gtk_window_t *win = &host->windows[i];
        if (!win->gtk_window) continue;
        const double w = (double)gtk_widget_get_width(GTK_WIDGET(win->gtk_window));
        const double h = (double)gtk_widget_get_height(GTK_WIDGET(win->gtk_window));
        GdkSurface *surface = gtk_native_get_surface(GTK_NATIVE(win->gtk_window));
        const double scale = surface ? gdk_surface_get_scale_factor(surface) : 1.0;
        if (w > 0 && h > 0 && (w != win->emitted_width || h != win->emitted_height || scale != win->emitted_scale)) {
            win->emitted_width = w;
            win->emitted_height = h;
            win->emitted_scale = scale;
            native_sdk_emit_resize(host, win);
            native_sdk_emit_window_frame(host, win, 1);
        }
    }
    native_sdk_emit(host, (native_sdk_gtk_event_t){ .kind = NATIVE_SDK_GTK_EVENT_FRAME });
    return G_SOURCE_CONTINUE;
}

static void on_resize(GtkWidget *widget, GParamSpec *pspec, gpointer data) {
    (void)pspec;
    (void)widget;
    native_sdk_gtk_window_t *win = data;
    native_sdk_schedule_placement_settle(win);
    native_sdk_emit_window_frame(win->host, win, 1);
    native_sdk_emit_resize(win->host, win);
}

/* Maximize and unmaximize are settle points of their own, and the frame
 * event reports the new live mode even when no allocation change
 * follows. A window never shown yet has no event to send: GTK re-notifies
 * a maximized open from inside the first present (for the main window,
 * before START), and the show path emits the window's frame anyway. A
 * window hidden after that still reports, or a change while it is
 * hidden would reach the store only with its next settle. */
static void on_maximized_changed(GtkWindow *window, GParamSpec *pspec, gpointer data) {
    (void)pspec;
    (void)window;
    native_sdk_gtk_window_t *win = data;
    native_sdk_settle_window_placement(win);
    if (win->shown_once) native_sdk_emit_window_frame(win->host, win, 1);
}

static void on_focus(GtkWindow *window, GParamSpec *pspec, gpointer data) {
    (void)pspec;
    (void)window;
    native_sdk_gtk_window_t *win = data;
    native_sdk_emit_window_frame(win->host, win, 1);
    native_sdk_emit_app_active_if_changed(win->host);
}

static gboolean on_close_request(GtkWindow *window, gpointer data) {
    (void)window;
    native_sdk_gtk_window_t *win = data;
    native_sdk_gtk_host_t *host = win->host;
    native_sdk_cancel_dialogs_for_window(host, win->id);
#if NATIVE_SDK_HAS_WEBKITGTK
    native_sdk_end_view_downloads(host, win->id, NULL);
#endif
    int closed_index = -1;
    for (int i = 0; i < host->window_count; i++) {
        if (&host->windows[i] == win) {
            closed_index = i;
            break;
        }
    }
    /* Just before destroy: fold a resize still inside its settle wait
     * into the placement the close event's save reads. */
    native_sdk_settle_window_placement(win);
    native_sdk_emit_window_frame(host, win, 0);

    if (closed_index >= 0) {
        native_sdk_clear_window(&host->windows[closed_index]);
    }

    int open_count = 0;
    for (int i = 0; i < host->window_count; i++) {
        if (host->windows[i].gtk_window) open_count++;
    }
    if (open_count == 0) {
        if (!host->did_shutdown) {
            host->did_shutdown = 1;
            native_sdk_emit(host, (native_sdk_gtk_event_t){ .kind = NATIVE_SDK_GTK_EVENT_SHUTDOWN });
        }
        if (host->frame_timer) {
            g_source_remove(host->frame_timer);
            host->frame_timer = 0;
        }
        g_application_quit(G_APPLICATION(host->app));
    }
    return FALSE;
}

#if NATIVE_SDK_HAS_WEBKITGTK
static const char *native_sdk_decision_uri(WebKitPolicyDecision *decision, WebKitPolicyDecisionType type) {
    if (type != WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION && type != WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION) return NULL;
    WebKitNavigationPolicyDecision *navigation = WEBKIT_NAVIGATION_POLICY_DECISION(decision);
    WebKitNavigationAction *action = webkit_navigation_policy_decision_get_navigation_action(navigation);
    WebKitURIRequest *request = action ? webkit_navigation_action_get_request(action) : NULL;
    return request ? webkit_uri_request_get_uri(request) : NULL;
}

/* The URL the navigation policy judges. A blob: URL belongs to the
 * document that made it, so it is judged by the URL inside it: a page's
 * <a download> of its own blob (blob:zero://app/...) is the page's own
 * origin, and WebKitGTK turns that navigation into a download only when
 * it is allowed. */
static const char *native_sdk_navigation_uri(WebKitPolicyDecision *decision, WebKitPolicyDecisionType type) {
    const char *uri = native_sdk_decision_uri(decision, type);
    return uri && g_str_has_prefix(uri, "blob:") ? uri + 5 : uri;
}
#endif /* NATIVE_SDK_HAS_WEBKITGTK */

#if GTK_CHECK_VERSION(4, 10, 0)
static void native_sdk_uri_launch_done(GObject *source_object, GAsyncResult *result, gpointer data) {
    (void)data;
    GtkUriLauncher *launcher = GTK_URI_LAUNCHER(source_object);
    GError *error = NULL;
    if (!gtk_uri_launcher_launch_finish(launcher, result, &error) && error) {
        g_warning("failed to open external URI: %s", error->message);
        g_error_free(error);
    }
    g_object_unref(launcher);
}
#endif

static void native_sdk_open_external_uri(GtkWindow *parent, const char *uri) {
#if GTK_CHECK_VERSION(4, 10, 0)
    GtkUriLauncher *launcher = gtk_uri_launcher_new(uri);
    gtk_uri_launcher_launch(launcher, parent, NULL, native_sdk_uri_launch_done, NULL);
#else
    G_GNUC_BEGIN_IGNORE_DEPRECATIONS
    gtk_show_uri(parent, uri, GDK_CURRENT_TIME);
    G_GNUC_END_IGNORE_DEPRECATIONS
#endif
}

#if NATIVE_SDK_HAS_WEBKITGTK
static const native_sdk_webview_policy_t *native_sdk_policy_for_view(native_sdk_gtk_host_t *host, WebKitWebView *web_view) {
    uint64_t window_id;
    return native_sdk_webview_policy(host->webview_policies, native_sdk_webview_identity(host, web_view, &window_id));
}

static void native_sdk_emit_child_navigation(native_sdk_gtk_window_t *win, native_sdk_gtk_webview_t *child) {
    const char *uri = child->reported_uri ? child->reported_uri : "";
    const char *title = child->reported_title ? child->reported_title : "";
    const char *failed = child->failed_uri ? child->failed_uri : "";
    native_sdk_emit(win->host, (native_sdk_gtk_event_t){
        .kind = NATIVE_SDK_GTK_EVENT_WEBVIEW_NAVIGATION, .window_id = win->id,
        .view_label = child->label, .view_label_len = strlen(child->label),
        .webview_url = uri, .webview_url_len = strlen(uri),
        .can_go_back = webkit_web_view_can_go_back(child->web_view),
        .can_go_forward = webkit_web_view_can_go_forward(child->web_view),
        .webview_loading = child->loading,
        .webview_title = title, .webview_title_len = strlen(title),
        .webview_error_reason = child->load_error,
        .webview_error_url = failed, .webview_error_url_len = strlen(failed),
    });
}

static native_sdk_gtk_webview_t *native_sdk_navigation_child(native_sdk_gtk_window_t *win, WebKitWebView *view) {
    uint64_t id;
    return native_sdk_find_webview(win, native_sdk_webview_identity(win->host, view, &id));
}

/* The URI property also changes during provisional loads. Only publish
 * the committed history item, including same-document replacements. */
static void native_sdk_report_navigation(WebKitWebView *view, GParamSpec *property, gpointer data) {
    native_sdk_gtk_window_t *win = data;
    native_sdk_gtk_webview_t *child = native_sdk_navigation_child(win, view);
    if (!child || child->provisional || child->error_page || !child->reported_uri) return;
    WebKitBackForwardListItem *item = webkit_back_forward_list_get_current_item(webkit_web_view_get_back_forward_list(view));
    const char *uri = item ? webkit_back_forward_list_item_get_uri(item) : NULL;
    if (!uri || g_strcmp0(uri, webkit_web_view_get_uri(view))) return;
    g_free(child->reported_uri);
    child->reported_uri = g_strdup(uri);
    if (property && !strcmp(g_param_spec_get_name(property), "title")) {
        g_free(child->reported_title);
        child->reported_title = g_strdup(webkit_web_view_get_title(view));
    }
    native_sdk_emit_child_navigation(win, child);
}

static void native_sdk_child_load_changed(WebKitWebView *view, WebKitLoadEvent event, gpointer data) {
    native_sdk_gtk_window_t *win = data;
    native_sdk_gtk_webview_t *child = native_sdk_navigation_child(win, view);
    if (!child) return;
    if (event == WEBKIT_LOAD_STARTED) {
        // The default failure handler loads a second, synthetic document
        // under the same URI. Ignore its entire lifecycle, including title.
        if (child->error_page == 1) {
            child->error_page = 2;
            return;
        }
        child->error_page = 0;
        child->loading = child->provisional = 1;
        child->tls_error = child->load_error = 0;
        g_clear_pointer(&child->failed_uri, g_free);
    } else if (child->error_page) {
        return;
    } else if (event == WEBKIT_LOAD_COMMITTED) {
        child->provisional = 0;
        g_free(child->reported_uri);
        child->reported_uri = g_strdup(webkit_web_view_get_uri(view));
        g_clear_pointer(&child->reported_title, g_free);
    } else if (event == WEBKIT_LOAD_FINISHED) {
        child->loading = child->provisional = 0;
    } else return;
    native_sdk_emit_child_navigation(win, child);
}

static int native_sdk_load_error_reason(GError *error) {
    if (g_error_matches(error, WEBKIT_NETWORK_ERROR, WEBKIT_NETWORK_ERROR_CANCELLED) ||
        g_error_matches(error, G_IO_ERROR, G_IO_ERROR_CANCELLED) ||
        g_error_matches(error, WEBKIT_POLICY_ERROR, WEBKIT_POLICY_ERROR_FRAME_LOAD_INTERRUPTED_BY_POLICY_CHANGE) ||
        g_error_matches(error, WEBKIT_MEDIA_ERROR, WEBKIT_MEDIA_ERROR_WILL_HANDLE_LOAD)) return 0;
    if (error->domain == G_TLS_ERROR) return NATIVE_SDK_WEBVIEW_ERROR_CERTIFICATE;
    if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_TIMED_OUT)) return NATIVE_SDK_WEBVIEW_ERROR_TIMEOUT;
    if (error->domain == G_RESOLVER_ERROR || g_error_matches(error, G_IO_ERROR, G_IO_ERROR_HOST_NOT_FOUND))
        return NATIVE_SDK_WEBVIEW_ERROR_HOST_NOT_FOUND;
    if (error->domain == G_IO_ERROR || g_error_matches(error, WEBKIT_NETWORK_ERROR, WEBKIT_NETWORK_ERROR_FAILED) ||
        g_error_matches(error, WEBKIT_NETWORK_ERROR, WEBKIT_NETWORK_ERROR_TRANSPORT))
        return NATIVE_SDK_WEBVIEW_ERROR_NETWORK;
    return NATIVE_SDK_WEBVIEW_ERROR_OTHER;
}

static gboolean native_sdk_child_tls_failed(WebKitWebView *view, const char *uri, GTlsCertificate *cert,
                                            GTlsCertificateFlags errors, gpointer data) {
    (void)uri;
    (void)cert;
    (void)errors;
    native_sdk_gtk_webview_t *child = native_sdk_navigation_child(data, view);
    if (child) child->tls_error = 1;
    return FALSE; // continue to load-failed and the engine's error page
}

static gboolean native_sdk_child_load_failed(WebKitWebView *view, WebKitLoadEvent event, const char *uri, GError *error, gpointer data) {
    native_sdk_gtk_window_t *win = data;
    native_sdk_gtk_webview_t *child = native_sdk_navigation_child(win, view);
    if (!child || child->error_page) return FALSE;
    int reason = child->tls_error ? NATIVE_SDK_WEBVIEW_ERROR_CERTIFICATE : native_sdk_load_error_reason(error);
    if (reason) {
        child->error_page = 1;
        if (event != WEBKIT_LOAD_COMMITTED && child->provisional) {
            child->load_error = reason;
            child->failed_uri = g_strdup(uri);
        }
    }
    child->loading = child->provisional = 0;
    native_sdk_emit_child_navigation(win, child);
    return FALSE;
}

static void native_sdk_history_changed(WebKitBackForwardList *list, WebKitBackForwardListItem *added, GList *removed, gpointer data) {
    (void)list;
    (void)added;
    (void)removed;
    WebKitWebView *view = data;
    native_sdk_report_navigation(view, NULL, g_object_get_data(G_OBJECT(view), "native-sdk-history-window"));
}

/* A page asked for a new window: a target=_blank link or form, or
 * window.open. WebViews open none of their own. An external URL that
 * security.navigation.external_links allows goes to the system browser, as
 * it would from the page itself; anything else is dropped with a note on
 * stderr. Only the origin is printed, since query strings can carry tokens.
 * A blob: URL is judged by the origin inside it. */
static void native_sdk_refuse_new_window(native_sdk_gtk_window_t *win, WebKitWebView *web_view, const char *uri, WebKitNavigationAction *action) {
    native_sdk_gtk_host_t *host = win->host;
    const char *policy_uri = uri && g_str_has_prefix(uri, "blob:") ? uri + 5 : uri;
    const int blank = !policy_uri || !policy_uri[0] || strncmp(policy_uri, "about:", 6) == 0;
    char *origin = blank ? NULL : native_sdk_origin_for_uri(policy_uri);
    const native_sdk_webview_policy_t *policy = native_sdk_policy_for_view(host, web_view);
    const int own = policy ? native_sdk_child_allows_uri(policy, uri) :
        blank || (origin && native_sdk_window_allows_asset_origin(win, origin)) ||
        native_sdk_policy_list_matches(host->allowed_origins, host->allowed_origins_count, policy_uri);
    if (!own && host->external_link_action == 1 && native_sdk_external_list_matches(host->allowed_external_urls, host->allowed_external_urls_count, uri)) {
        native_sdk_open_external_uri(win->gtk_window, uri);
        g_free(origin);
        return;
    }
    if (own && policy && native_sdk_webview_http_url(uri) && action && webkit_navigation_action_is_user_gesture(action)) {
        native_sdk_emit(host, (native_sdk_gtk_event_t){
            .kind = NATIVE_SDK_GTK_EVENT_WEBVIEW_NEW_WINDOW, .window_id = win->id,
            .view_label = policy->label, .view_label_len = strlen(policy->label),
            .webview_url = uri, .webview_url_len = strlen(uri),
        });
    }
    const char *shown = blank ? (policy_uri && policy_uri[0] ? policy_uri : "about:blank") : origin;
    if (own)
        fprintf(stderr, "native-sdk: blocked a new window for %s: WebViews open no windows of their own; open app windows through the window API\n", shown);
    else
        fprintf(stderr, "native-sdk: blocked a new window for %s: security.navigation.external_links does not allow it\n", shown);
    g_free(origin);
}

/* window.open: WebKitGTK asks for a new web view without a NEW_WINDOW_ACTION
 * decision first. Returning NULL opens nothing, and the page's window.open
 * returns null. */
static GtkWidget *on_webview_create(WebKitWebView *web_view, WebKitNavigationAction *action, gpointer data) {
    WebKitURIRequest *request = action ? webkit_navigation_action_get_request(action) : NULL;
    native_sdk_refuse_new_window(data, web_view, request ? webkit_uri_request_get_uri(request) : NULL, action);
    return NULL;
}

static gboolean on_decide_policy(WebKitWebView *web_view, WebKitPolicyDecision *decision, WebKitPolicyDecisionType type, gpointer data) {
    if (type == WEBKIT_POLICY_DECISION_TYPE_RESPONSE) return native_sdk_decide_response(decision);
    /* A target=_blank link or form: ignoring it opens nothing and asks for
     * no new web view. */
    if (type == WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION) {
        WebKitNavigationAction *action = webkit_navigation_policy_decision_get_navigation_action(WEBKIT_NAVIGATION_POLICY_DECISION(decision));
        native_sdk_refuse_new_window(data, web_view, native_sdk_decision_uri(decision, type), action);
        webkit_policy_decision_ignore(decision);
        return TRUE;
    }
    native_sdk_gtk_window_t *win = data;
    native_sdk_gtk_host_t *host = win->host;
    const native_sdk_webview_policy_t *policy = native_sdk_policy_for_view(host, web_view);
    const char *uri = policy ? native_sdk_decision_uri(decision, type) : native_sdk_navigation_uri(decision, type);
    int allowed;
    if (policy) {
        allowed = native_sdk_child_allows_uri(policy, uri);
    } else {
        char *origin = native_sdk_origin_for_uri(uri);
        allowed = !uri || !uri[0] || strncmp(uri, "about:", 6) == 0 ||
            (origin && native_sdk_window_allows_asset_origin(win, origin)) ||
            native_sdk_policy_list_matches(host->allowed_origins, host->allowed_origins_count, uri);
        g_free(origin);
    }
    if (allowed) {
        webkit_policy_decision_use(decision);
        return TRUE;
    }

    if (host->external_link_action == 1 && native_sdk_external_list_matches(host->allowed_external_urls, host->allowed_external_urls_count, uri)) {
        native_sdk_open_external_uri(win->gtk_window, uri);
        webkit_policy_decision_ignore(decision);
        return TRUE;
    }

    webkit_policy_decision_ignore(decision);
    return TRUE;
}

static void on_bridge_message(WebKitUserContentManager *manager, JSCValue *js_result, gpointer data) {
    native_sdk_gtk_window_t *win = data;
    native_sdk_gtk_host_t *host = win->host;
    if (!host->bridge_callback) return;

    char *message = jsc_value_to_string(js_result);
    if (!message) return;

    const char *label = "main";
    WebKitWebView *source_webview = win->web_view;
    if (manager != win->content_manager) {
        for (int i = 0; i < win->webview_count; i++) {
            if (win->webviews[i].content_manager == manager) {
                label = win->webviews[i].label ? win->webviews[i].label : "webview";
                source_webview = win->webviews[i].web_view;
                break;
            }
        }
    }
    /* source_webview is NULL only if the sending manager matched nothing
     * (a message can only originate from a WebView this host created, so
     * this is belt-and-braces); origin_for_uri already maps NULL to the
     * inline origin. */
    const char *uri = source_webview ? webkit_web_view_get_uri(source_webview) : NULL;
    char *computed_origin = native_sdk_origin_for_uri(uri);
    /* A private asset origin aliases the public app origin only while
     * the main view is still on that asset source. */
    if (source_webview == win->web_view && win->bridge_origin && win->asset_origin &&
        native_sdk_strings_equal(win->asset_origin, computed_origin)) {
        g_free(computed_origin);
        computed_origin = g_strdup(win->bridge_origin);
    }
    host->bridge_callback(host->bridge_context, win->id, label, strlen(label), message, strlen(message), computed_origin, strlen(computed_origin));
    g_free(computed_origin);
    g_free(message);
}

static void native_sdk_setup_bridge(native_sdk_gtk_window_t *win) {
    WebKitUserContentManager *manager = win->content_manager;
    g_signal_connect(manager, "script-message-received::nativeSdkBridge", G_CALLBACK(on_bridge_message), win);
    webkit_user_content_manager_register_script_message_handler(manager, "nativeSdkBridge", NULL);

    WebKitUserScript *script = webkit_user_script_new(
        native_sdk_bridge_script(),
        WEBKIT_USER_CONTENT_INJECT_TOP_FRAME,
        WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START,
        NULL, NULL);
    webkit_user_content_manager_add_script(manager, script);
    webkit_user_script_unref(script);
}

/* The zoom one step in or out from `current`, over the levels the Windows
 * host steps through (Chromium's), so a zoom key moves the same way on
 * every platform. */
static double native_sdk_stepped_webview_zoom(double current, int step) {
    static const double levels[] = {0.25, 1.0 / 3.0, 0.5, 2.0 / 3.0, 0.75, 0.8, 0.9, 1.0, 1.1, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0, 4.0, 5.0};
    const size_t count = sizeof(levels) / sizeof(levels[0]);
    if (step > 0) {
        for (size_t index = 0; index < count; index++) {
            if (levels[index] > current + 0.001) return levels[index];
        }
        return levels[count - 1];
    }
    for (size_t index = count; index-- > 0;) {
        if (levels[index] < current - 0.001) return levels[index];
    }
    return levels[0];
}

/* The zoom the app last set on a WebView (native_sdk_gtk_set_webview_zoom),
 * which Ctrl+0 returns to: 1.0 until it sets one. */
static void native_sdk_remember_webview_app_zoom(WebKitWebView *web_view, double zoom) {
    double *stored = g_new(double, 1);
    *stored = zoom;
    g_object_set_data_full(G_OBJECT(web_view), "native-sdk-app-zoom", stored, g_free);
}

static double native_sdk_webview_app_zoom(WebKitWebView *web_view) {
    const double *stored = g_object_get_data(G_OBJECT(web_view), "native-sdk-app-zoom");
    return stored ? *stored : 1.0;
}

/* One Ctrl+wheel scroll on a WebView of an app that turned zoom on: a zoom
 * step per wheel notch, as on Windows. A touchpad or high-resolution wheel
 * scrolls in fractions of a notch; they add up to a step, and none of them
 * scrolls the page meanwhile. A change of direction starts over. */
static void native_sdk_webview_zoom_wheel(WebKitWebView *web_view, double dy) {
    double *pending = g_object_get_data(G_OBJECT(web_view), "native-sdk-zoom-wheel");
    if (!pending) {
        pending = g_new0(double, 1);
        g_object_set_data_full(G_OBJECT(web_view), "native-sdk-zoom-wheel", pending, g_free);
    }
    if ((*pending < 0 && dy > 0) || (*pending > 0 && dy < 0)) *pending = 0;
    *pending += dy;
    while (*pending <= -1 || *pending >= 1) {
        const int step = *pending < 0 ? 1 : -1;
        *pending += step;
        webkit_web_view_set_zoom_level(web_view, native_sdk_stepped_webview_zoom(webkit_web_view_get_zoom_level(web_view), step));
    }
}

/* Ctrl+wheel zooms; WebKitGTK only hands the wheel to the page. */
static gboolean native_sdk_webview_zoom_scroll(GtkEventControllerScroll *controller, double dx, double dy, gpointer data) {
    (void)dx;
    if (!(gtk_event_controller_get_current_event_state(GTK_EVENT_CONTROLLER(controller)) & GDK_CONTROL_MASK)) return FALSE;
    native_sdk_webview_zoom_wheel(WEBKIT_WEB_VIEW(data), dy);
    return TRUE;
}

/* Ctrl+Plus (or Ctrl+=), Ctrl+Minus and Ctrl+0 zoom the focused WebView of
 * an app that turned zoom on; WebKitGTK has no zoom keys of its own. The
 * window's key handler calls this after the app's shortcuts declined the
 * key. Ctrl+0 returns to the zoom the app set. */
static gboolean native_sdk_webview_zoom_key(native_sdk_gtk_window_t *win, guint keyval, GdkModifierType state) {
    if (!win || !win->host || !win->host->webview_zoom) return FALSE;
    if (!(state & GDK_CONTROL_MASK) || (state & (GDK_ALT_MASK | GDK_SUPER_MASK | GDK_META_MASK))) return FALSE;
    int step;
    switch (keyval) {
        case GDK_KEY_plus:
        case GDK_KEY_equal:
        case GDK_KEY_KP_Add:
            step = 1;
            break;
        case GDK_KEY_minus:
        case GDK_KEY_KP_Subtract:
            step = -1;
            break;
        case GDK_KEY_0:
        case GDK_KEY_KP_0:
            step = 0;
            break;
        default:
            return FALSE;
    }
    GtkWidget *focus = gtk_window_get_focus(GTK_WINDOW(win->gtk_window));
    GtkWidget *view = focus ? gtk_widget_get_ancestor(focus, WEBKIT_TYPE_WEB_VIEW) : NULL;
    if (!view) return FALSE;
    WebKitWebView *web_view = WEBKIT_WEB_VIEW(view);
    webkit_web_view_set_zoom_level(web_view, step == 0 ? native_sdk_webview_app_zoom(web_view) : native_sdk_stepped_webview_zoom(webkit_web_view_get_zoom_level(web_view), step));
    return TRUE;
}

/* The view a WebView is to the runtime: its window and label ("main" for a
 * window's main view), or NULL when it belongs to no window of this host. */
static const char *native_sdk_webview_identity(native_sdk_gtk_host_t *host, WebKitWebView *web_view, uint64_t *window_id) {
    if (!host || !web_view) return NULL;
    for (int w = 0; w < host->window_count; w++) {
        native_sdk_gtk_window_t *win = &host->windows[w];
        if (win->web_view == web_view) {
            *window_id = win->id;
            return "main";
        }
        for (int i = 0; i < win->webview_count; i++) {
            if (win->webviews[i].web_view == web_view) {
                *window_id = win->id;
                return win->webviews[i].label;
            }
        }
    }
    return NULL;
}

/* A response to a navigation the host has already allowed. WebKitGTK's own
 * handler decides it (an attachment downloads, a type it can show is
 * shown), except that a type it cannot show downloads as well, as it does
 * in Chromium and Safari, instead of being dropped. */
static gboolean native_sdk_decide_response(WebKitPolicyDecision *decision) {
    WebKitResponsePolicyDecision *response = WEBKIT_RESPONSE_POLICY_DECISION(decision);
    if (webkit_response_policy_decision_is_mime_type_supported(response)) return FALSE;
    WebKitURIResponse *uri_response = webkit_response_policy_decision_get_response(response);
    if (uri_response && webkit_uri_response_get_status_code(uri_response) == 204) return FALSE;
    webkit_policy_decision_download(decision);
    return TRUE;
}

/* One download a page started, until it ends. The host keeps it in
 * host->downloads; once the host is gone, `host` is NULL and nothing more
 * is reported. A save dialog still open keeps it alive until it answers. */
typedef struct native_sdk_gtk_download {
    native_sdk_gtk_host_t *host;
    WebKitDownload *download;
    uint64_t id;
    uint64_t window_id;
    char *label;
    char *url;
    char *path;
    GtkFileDialog *dialog;
    GCancellable *cancellable;
    int ended;
} native_sdk_gtk_download_t;

static void native_sdk_download_free(native_sdk_gtk_download_t *entry) {
    g_signal_handlers_disconnect_by_data(entry->download, entry);
    g_object_unref(entry->download);
    g_free(entry->label);
    g_free(entry->url);
    g_free(entry->path);
    g_free(entry);
}

static void native_sdk_download_report(native_sdk_gtk_download_t *entry, int state) {
    native_sdk_gtk_host_t *host = entry->host;
    if (!host || host->did_shutdown) return;
    const char *path = entry->path ? entry->path : "";
    native_sdk_emit(host, (native_sdk_gtk_event_t){
        .kind = NATIVE_SDK_GTK_EVENT_WEBVIEW_DOWNLOAD,
        .window_id = entry->window_id,
        .view_label = entry->label,
        .view_label_len = strlen(entry->label),
        .download_id = entry->id,
        .download_state = state,
        .download_url = entry->url,
        .download_url_len = strlen(entry->url),
        .download_path = path,
        .download_path_len = strlen(path),
    });
}

/* Report how the download ended, once, and let it go. A download whose
 * save dialog is still open goes when the dialog answers. */
static void native_sdk_download_end(native_sdk_gtk_download_t *entry, int state) {
    if (entry->ended) return;
    entry->ended = 1;
    native_sdk_download_report(entry, state);
    if (entry->host && entry->host->downloads) g_ptr_array_remove(entry->host->downloads, entry);
    if (entry->dialog) {
        g_cancellable_cancel(entry->cancellable);
        return;
    }
    native_sdk_download_free(entry);
}

/* A download's URL as the app sees it: a data: URL without its payload,
 * which can be megabytes long. */
static char *native_sdk_download_report_url(const char *uri) {
    if (!uri) return g_strdup("");
    if (g_str_has_prefix(uri, "data:")) {
        const char *comma = strchr(uri, ',');
        if (comma) return g_strndup(uri, (gsize)(comma - uri));
    }
    return g_strdup(uri);
}

/* dir/name when no file has that name, else the first free
 * "name (n).ext" beside it, as browsers number a download. */
static char *native_sdk_unique_download_path(const char *dir, const char *name) {
    char *path = g_build_filename(dir, name, NULL);
    if (!g_file_test(path, G_FILE_TEST_EXISTS)) return path;
    const char *dot = strrchr(name, '.');
    if (!dot || dot == name) dot = name + strlen(name);
    char *stem = g_strndup(name, (gsize)(dot - name));
    for (int number = 1; number < 10000; number++) {
        char *candidate_name = g_strdup_printf("%s (%d)%s", stem, number, dot);
        char *candidate = g_build_filename(dir, candidate_name, NULL);
        g_free(candidate_name);
        if (!g_file_test(candidate, G_FILE_TEST_EXISTS)) {
            g_free(stem);
            g_free(path);
            return candidate;
        }
        g_free(candidate);
    }
    g_free(stem);
    return path;
}

static const char *native_sdk_downloads_dir(void) {
    const char *dir = g_get_user_special_dir(G_USER_DIRECTORY_DOWNLOAD);
    return dir ? dir : g_get_home_dir();
}

static void native_sdk_download_start_writing(native_sdk_gtk_download_t *entry, char *path, gboolean overwrite) {
    entry->path = path;
    webkit_download_set_allow_overwrite(entry->download, overwrite);
    webkit_download_set_destination(entry->download, path);
    native_sdk_download_report(entry, NATIVE_SDK_DOWNLOAD_STARTED);
}

static void native_sdk_download_dialog_done(GObject *source, GAsyncResult *result, gpointer data) {
    native_sdk_gtk_download_t *entry = data;
    GError *error = NULL;
    GFile *file = NULL;
    file = gtk_file_dialog_save_finish(GTK_FILE_DIALOG(source), result, &error);
    char *path = file ? g_file_get_path(file) : NULL;
    if (file) g_object_unref(file);
    if (error) g_error_free(error);
    g_clear_object(&entry->dialog);
    g_clear_object(&entry->cancellable);
    if (entry->ended) {
        g_free(path);
        native_sdk_download_free(entry);
        return;
    }
    if (path && entry->host) {
        /* The dialog already asked before replacing a file. */
        native_sdk_download_start_writing(entry, path, TRUE);
        return;
    }
    g_free(path);
    WebKitDownload *download = g_object_ref(entry->download);
    native_sdk_download_end(entry, NATIVE_SDK_DOWNLOAD_CANCELLED);
    webkit_download_cancel(download);
    g_object_unref(download);
}

/* Where the download goes, from the manifest's webview.downloads: a save
 * dialog on the download's window, the Downloads folder without asking,
 * or nowhere. */
static gboolean native_sdk_download_decide_destination(WebKitDownload *download, const char *suggested_filename, gpointer data) {
    native_sdk_gtk_download_t *entry = data;
    native_sdk_gtk_host_t *host = entry->host;
    const native_sdk_webview_policy_t *policy = host ? native_sdk_webview_policy(host->webview_policies, entry->label) : NULL;
    WebKitURIResponse *response = webkit_download_get_response(download);
    const char *uri = response ? webkit_uri_response_get_uri(response) : entry->url;
    if (!host || host->webview_downloads == NATIVE_SDK_DOWNLOADS_DENY || (policy && !native_sdk_child_allows_uri(policy, uri))) {
        native_sdk_download_end(entry, NATIVE_SDK_DOWNLOAD_CANCELLED);
        webkit_download_cancel(download);
        return TRUE;
    }
    char *name = suggested_filename && suggested_filename[0] ? g_path_get_basename(suggested_filename) : g_strdup("download");
    if (host->webview_downloads == NATIVE_SDK_DOWNLOADS_FOLDER) {
        native_sdk_download_start_writing(entry, native_sdk_unique_download_path(native_sdk_downloads_dir(), name), FALSE);
        g_free(name);
        return TRUE;
    }
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, entry->window_id);
    GtkFileDialog *dialog = gtk_file_dialog_new();
    GFile *folder = g_file_new_for_path(native_sdk_downloads_dir());
    gtk_file_dialog_set_initial_folder(dialog, folder);
    g_object_unref(folder);
    gtk_file_dialog_set_initial_name(dialog, name);
    g_free(name);
    entry->dialog = dialog;
    entry->cancellable = g_cancellable_new();
    gtk_file_dialog_save(dialog, win ? GTK_WINDOW(win->gtk_window) : NULL, entry->cancellable, native_sdk_download_dialog_done, entry);
    return TRUE;
}

static void native_sdk_download_failed(WebKitDownload *download, GError *error, gpointer data) {
    (void)download;
    const gboolean cancelled = error && g_error_matches(error, WEBKIT_DOWNLOAD_ERROR, WEBKIT_DOWNLOAD_ERROR_CANCELLED_BY_USER);
    native_sdk_download_end(data, cancelled ? NATIVE_SDK_DOWNLOAD_CANCELLED : NATIVE_SDK_DOWNLOAD_FAILED);
}

/* WebKit emits finished after failed too; native_sdk_download_end takes
 * the first. */
static void native_sdk_download_finished(WebKitDownload *download, gpointer data) {
    (void)download;
    native_sdk_download_end(data, NATIVE_SDK_DOWNLOAD_COMPLETED);
}

static void native_sdk_download_started(WebKitNetworkSession *session, WebKitDownload *download, gpointer data) {
    (void)session;
    native_sdk_gtk_host_t *host = data;
    if (!host || host->did_shutdown) return;
    uint64_t window_id = 0;
    const char *label = native_sdk_webview_identity(host, webkit_download_get_web_view(download), &window_id);
    native_sdk_gtk_download_t *entry = g_new0(native_sdk_gtk_download_t, 1);
    entry->host = host;
    entry->download = g_object_ref(download);
    entry->id = ++host->next_download_id;
    entry->window_id = window_id;
    entry->label = g_strdup(label ? label : "");
    WebKitURIRequest *request = webkit_download_get_request(download);
    entry->url = native_sdk_download_report_url(request ? webkit_uri_request_get_uri(request) : NULL);
    g_ptr_array_add(host->downloads, entry);
    g_signal_connect(download, "decide-destination", G_CALLBACK(native_sdk_download_decide_destination), entry);
    g_signal_connect(download, "failed", G_CALLBACK(native_sdk_download_failed), entry);
    g_signal_connect(download, "finished", G_CALLBACK(native_sdk_download_finished), entry);
}

/* Follow the downloads of a WebView's network session, once per session. */
static void native_sdk_follow_downloads(native_sdk_gtk_host_t *host, WebKitWebView *web_view) {
    WebKitNetworkSession *session = webkit_web_view_get_network_session(web_view);
    if (!host || !session) return;
    if (!host->download_sessions) host->download_sessions = g_ptr_array_new();
    if (!host->downloads) host->downloads = g_ptr_array_new();
    for (guint i = 0; i < host->download_sessions->len; i++) {
        if (g_ptr_array_index(host->download_sessions, i) == session) return;
    }
    g_ptr_array_add(host->download_sessions, g_object_ref(session));
    g_signal_connect(session, "download-started", G_CALLBACK(native_sdk_download_started), host);
}

/* The downloads of a view that is closing (or, with a NULL label, of every
 * view of a closing window) end with it, as on Windows: an open save dialog
 * is cancelled, and its download then reports cancelled; a download writing
 * its file is cancelled. */
static void native_sdk_end_view_downloads(native_sdk_gtk_host_t *host, uint64_t window_id, const char *label) {
    if (!host || !host->downloads) return;
    GPtrArray *ending = g_ptr_array_new();
    for (guint i = 0; i < host->downloads->len; i++) {
        native_sdk_gtk_download_t *entry = g_ptr_array_index(host->downloads, i);
        if (entry->window_id == window_id && (!label || strcmp(entry->label, label) == 0)) g_ptr_array_add(ending, entry);
    }
    /* Cancelling can end a download, and drop it from host->downloads, at
     * once. */
    for (guint i = 0; i < ending->len; i++) {
        native_sdk_gtk_download_t *entry = g_ptr_array_index(ending, i);
        if (entry->cancellable) {
            g_cancellable_cancel(entry->cancellable);
        } else {
            WebKitDownload *download = g_object_ref(entry->download);
            webkit_download_cancel(download);
            g_object_unref(download);
        }
    }
    g_ptr_array_free(ending, TRUE);
}

/* Host teardown: sessions stop reporting to it, and downloads still going
 * forget it (an open save dialog is cancelled). */
static void native_sdk_detach_downloads(native_sdk_gtk_host_t *host) {
    if (host->download_sessions) {
        for (guint i = 0; i < host->download_sessions->len; i++) {
            WebKitNetworkSession *session = g_ptr_array_index(host->download_sessions, i);
            g_signal_handlers_disconnect_by_data(session, host);
            g_object_unref(session);
        }
        g_ptr_array_free(host->download_sessions, TRUE);
        host->download_sessions = NULL;
    }
    if (host->downloads) {
        GPtrArray *downloads = host->downloads;
        host->downloads = NULL;
        for (guint i = 0; i < downloads->len; i++) {
            native_sdk_gtk_download_t *entry = g_ptr_array_index(downloads, i);
            entry->host = NULL;
            if (entry->cancellable) g_cancellable_cancel(entry->cancellable);
        }
        g_ptr_array_free(downloads, TRUE);
    }
}

/* The permission prompt's words, in English, Simplified or Traditional
 * Chinese by the user's language; the question takes the name of the page's
 * site or of the app. */
typedef enum {
    NATIVE_SDK_ASK_CAMERA,
    NATIVE_SDK_ASK_MICROPHONE,
    NATIVE_SDK_ASK_CAMERA_AND_MICROPHONE,
    NATIVE_SDK_ASK_LOCATION,
    NATIVE_SDK_ASK_NOTIFICATIONS,
    NATIVE_SDK_ASK_CLIPBOARD,
} native_sdk_permission_question_t;

static int native_sdk_prompt_language(void) {
    const char *const *languages = g_get_language_names();
    const char *language = languages && languages[0] ? languages[0] : "C";
    if (!g_str_has_prefix(language, "zh")) return 0;
    if (strstr(language, "TW") || strstr(language, "HK") || strstr(language, "MO") || strstr(language, "Hant")) return 2;
    return 1;
}

static const char *native_sdk_permission_question(native_sdk_permission_question_t question, int language) {
    static const char *const questions[][3] = {
        { "Allow \xe2\x80\x9c%s\xe2\x80\x9d to use your camera?", "\xe5\x85\x81\xe8\xae\xb8\xe2\x80\x9c%s\xe2\x80\x9d\xe4\xbd\xbf\xe7\x94\xa8\xe4\xbd\xa0\xe7\x9a\x84\xe6\x91\x84\xe5\x83\x8f\xe5\xa4\xb4\xe5\x90\x97\xef\xbc\x9f", "\xe5\x85\x81\xe8\xa8\xb1\xe3\x80\x8c%s\xe3\x80\x8d\xe4\xbd\xbf\xe7\x94\xa8\xe4\xbd\xa0\xe7\x9a\x84\xe7\x9b\xb8\xe6\xa9\x9f\xe5\x97\x8e\xef\xbc\x9f" },
        { "Allow \xe2\x80\x9c%s\xe2\x80\x9d to use your microphone?", "\xe5\x85\x81\xe8\xae\xb8\xe2\x80\x9c%s\xe2\x80\x9d\xe4\xbd\xbf\xe7\x94\xa8\xe4\xbd\xa0\xe7\x9a\x84\xe9\xba\xa6\xe5\x85\x8b\xe9\xa3\x8e\xe5\x90\x97\xef\xbc\x9f", "\xe5\x85\x81\xe8\xa8\xb1\xe3\x80\x8c%s\xe3\x80\x8d\xe4\xbd\xbf\xe7\x94\xa8\xe4\xbd\xa0\xe7\x9a\x84\xe9\xba\xa5\xe5\x85\x8b\xe9\xa2\xa8\xe5\x97\x8e\xef\xbc\x9f" },
        { "Allow \xe2\x80\x9c%s\xe2\x80\x9d to use your camera and microphone?", "\xe5\x85\x81\xe8\xae\xb8\xe2\x80\x9c%s\xe2\x80\x9d\xe4\xbd\xbf\xe7\x94\xa8\xe4\xbd\xa0\xe7\x9a\x84\xe6\x91\x84\xe5\x83\x8f\xe5\xa4\xb4\xe5\x92\x8c\xe9\xba\xa6\xe5\x85\x8b\xe9\xa3\x8e\xe5\x90\x97\xef\xbc\x9f", "\xe5\x85\x81\xe8\xa8\xb1\xe3\x80\x8c%s\xe3\x80\x8d\xe4\xbd\xbf\xe7\x94\xa8\xe4\xbd\xa0\xe7\x9a\x84\xe7\x9b\xb8\xe6\xa9\x9f\xe5\x92\x8c\xe9\xba\xa5\xe5\x85\x8b\xe9\xa2\xa8\xe5\x97\x8e\xef\xbc\x9f" },
        { "Allow \xe2\x80\x9c%s\xe2\x80\x9d to use your current location?", "\xe5\x85\x81\xe8\xae\xb8\xe2\x80\x9c%s\xe2\x80\x9d\xe4\xbd\xbf\xe7\x94\xa8\xe4\xbd\xa0\xe5\xbd\x93\xe5\x89\x8d\xe7\x9a\x84\xe4\xbd\x8d\xe7\xbd\xae\xe5\x90\x97\xef\xbc\x9f", "\xe5\x85\x81\xe8\xa8\xb1\xe3\x80\x8c%s\xe3\x80\x8d\xe4\xbd\xbf\xe7\x94\xa8\xe4\xbd\xa0\xe7\x9b\xae\xe5\x89\x8d\xe7\x9a\x84\xe4\xbd\x8d\xe7\xbd\xae\xe5\x97\x8e\xef\xbc\x9f" },
        { "Allow \xe2\x80\x9c%s\xe2\x80\x9d to show notifications?", "\xe5\x85\x81\xe8\xae\xb8\xe2\x80\x9c%s\xe2\x80\x9d\xe6\x98\xbe\xe7\xa4\xba\xe9\x80\x9a\xe7\x9f\xa5\xe5\x90\x97\xef\xbc\x9f", "\xe5\x85\x81\xe8\xa8\xb1\xe3\x80\x8c%s\xe3\x80\x8d\xe9\xa1\xaf\xe7\xa4\xba\xe9\x80\x9a\xe7\x9f\xa5\xe5\x97\x8e\xef\xbc\x9f" },
        { "Allow \xe2\x80\x9c%s\xe2\x80\x9d to read your clipboard?", "\xe5\x85\x81\xe8\xae\xb8\xe2\x80\x9c%s\xe2\x80\x9d\xe8\xaf\xbb\xe5\x8f\x96\xe4\xbd\xa0\xe7\x9a\x84\xe5\x89\xaa\xe8\xb4\xb4\xe6\x9d\xbf\xe5\x90\x97\xef\xbc\x9f", "\xe5\x85\x81\xe8\xa8\xb1\xe3\x80\x8c%s\xe3\x80\x8d\xe8\xae\x80\xe5\x8f\x96\xe4\xbd\xa0\xe7\x9a\x84\xe5\x89\xaa\xe8\xb2\xbc\xe7\xb0\xbf\xe5\x97\x8e\xef\xbc\x9f" },
    };
    return questions[question][language];
}

/* The site whose page asks, for http and https pages; the app's own name
 * for its own pages. */
static char *native_sdk_permission_subject(native_sdk_gtk_host_t *host, WebKitWebView *web_view) {
    const char *uri = webkit_web_view_get_uri(web_view);
    if (uri && (g_str_has_prefix(uri, "https://") || g_str_has_prefix(uri, "http://"))) {
        GUri *parsed = g_uri_parse(uri, G_URI_FLAGS_NONE, NULL);
        if (parsed) {
            char *site = g_strdup(g_uri_get_host(parsed));
            g_uri_unref(parsed);
            if (site && site[0]) return site;
            g_free(site);
        }
    }
    if (host->webview_display_name && host->webview_display_name[0]) return g_strdup(host->webview_display_name);
    return g_strdup(host->app_name ? host->app_name : "");
}

static void native_sdk_permission_prompt_done(GObject *source, GAsyncResult *result, gpointer data) {
    WebKitPermissionRequest *request = data;
    GError *error = NULL;
    const int choice = gtk_alert_dialog_choose_finish(GTK_ALERT_DIALOG(source), result, &error);
    if (!error && choice == 1) {
        webkit_permission_request_allow(request);
    } else {
        webkit_permission_request_deny(request);
    }
    if (error) g_error_free(error);
    g_object_unref(request);
}

/* WebKitGTK has no prompt of its own and denies; "ask" shows the SDK's,
 * like Safari's: Don't Allow (Escape) and Allow, neither the default. */
static void native_sdk_ask_permission(native_sdk_gtk_host_t *host, WebKitWebView *web_view, WebKitPermissionRequest *request, native_sdk_permission_question_t question) {
    static const char *const allow_labels[] = { "Allow", "\xe5\x85\x81\xe8\xae\xb8", "\xe5\x85\x81\xe8\xa8\xb1" };
    static const char *const deny_labels[] = { "Don\xe2\x80\x99t Allow", "\xe4\xb8\x8d\xe5\x85\x81\xe8\xae\xb8", "\xe4\xb8\x8d\xe5\x85\x81\xe8\xa8\xb1" };
    const int language = native_sdk_prompt_language();
    char *subject = native_sdk_permission_subject(host, web_view);
    char *message = g_strdup_printf(native_sdk_permission_question(question, language), subject);
    g_free(subject);
    GtkAlertDialog *dialog = gtk_alert_dialog_new("%s", message);
    g_free(message);
    const char *buttons[] = { deny_labels[language], allow_labels[language], NULL };
    gtk_alert_dialog_set_buttons(dialog, buttons);
    gtk_alert_dialog_set_cancel_button(dialog, 0);
    gtk_alert_dialog_set_default_button(dialog, -1);
    GtkRoot *root = gtk_widget_get_root(GTK_WIDGET(web_view));
    gtk_alert_dialog_choose(dialog, root && GTK_IS_WINDOW(root) ? GTK_WINDOW(root) : NULL, NULL, native_sdk_permission_prompt_done, g_object_ref(request));
    g_object_unref(dialog);
}

/* A page's permission request, answered from the manifest's
 * webview.permissions. A camera and microphone request is allowed only
 * when both are, and denied when either is. Device labels follow the
 * camera and microphone; kinds the manifest does not cover keep WebKitGTK's
 * default, which denies (except pointer lock). */
static gboolean native_sdk_permission_request(WebKitWebView *web_view, WebKitPermissionRequest *request, gpointer data) {
    native_sdk_gtk_host_t *host = data;
    if (!host) return FALSE;
    const native_sdk_webview_policy_t *view_policy = native_sdk_policy_for_view(host, web_view);
    const int *policy = view_policy ? view_policy->permissions : host->webview_permissions;
    int answer = NATIVE_SDK_PERMISSION_ASK;
    native_sdk_permission_question_t question = NATIVE_SDK_ASK_CAMERA;
    if (WEBKIT_IS_USER_MEDIA_PERMISSION_REQUEST(request)) {
        WebKitUserMediaPermissionRequest *media = WEBKIT_USER_MEDIA_PERMISSION_REQUEST(request);
        const gboolean audio = webkit_user_media_permission_is_for_audio_device(media);
        const gboolean video = webkit_user_media_permission_is_for_video_device(media);
        if (!audio && !video) return FALSE;
        const int camera = video ? policy[NATIVE_SDK_PERMISSION_CAMERA] : NATIVE_SDK_PERMISSION_ALLOW;
        const int microphone = audio ? policy[NATIVE_SDK_PERMISSION_MICROPHONE] : NATIVE_SDK_PERMISSION_ALLOW;
        if (camera == NATIVE_SDK_PERMISSION_DENY || microphone == NATIVE_SDK_PERMISSION_DENY) answer = NATIVE_SDK_PERMISSION_DENY;
        else if (camera == NATIVE_SDK_PERMISSION_ALLOW && microphone == NATIVE_SDK_PERMISSION_ALLOW) answer = NATIVE_SDK_PERMISSION_ALLOW;
        question = audio && video ? NATIVE_SDK_ASK_CAMERA_AND_MICROPHONE : (video ? NATIVE_SDK_ASK_CAMERA : NATIVE_SDK_ASK_MICROPHONE);
    } else if (WEBKIT_IS_DEVICE_INFO_PERMISSION_REQUEST(request)) {
        if (policy[NATIVE_SDK_PERMISSION_CAMERA] != NATIVE_SDK_PERMISSION_ALLOW && policy[NATIVE_SDK_PERMISSION_MICROPHONE] != NATIVE_SDK_PERMISSION_ALLOW) return FALSE;
        webkit_permission_request_allow(request);
        return TRUE;
    } else if (WEBKIT_IS_GEOLOCATION_PERMISSION_REQUEST(request)) {
        answer = policy[NATIVE_SDK_PERMISSION_GEOLOCATION];
        question = NATIVE_SDK_ASK_LOCATION;
    } else if (WEBKIT_IS_NOTIFICATION_PERMISSION_REQUEST(request)) {
        answer = policy[NATIVE_SDK_PERMISSION_NOTIFICATIONS];
        question = NATIVE_SDK_ASK_NOTIFICATIONS;
#ifdef WEBKIT_TYPE_CLIPBOARD_PERMISSION_REQUEST
    } else if (WEBKIT_IS_CLIPBOARD_PERMISSION_REQUEST(request)) {
        answer = policy[NATIVE_SDK_PERMISSION_CLIPBOARD_READ];
        question = NATIVE_SDK_ASK_CLIPBOARD;
#endif
    } else {
        return FALSE;
    }
    if (answer == NATIVE_SDK_PERMISSION_ALLOW) {
        webkit_permission_request_allow(request);
    } else if (answer == NATIVE_SDK_PERMISSION_DENY) {
        webkit_permission_request_deny(request);
    } else {
        native_sdk_ask_permission(host, web_view, request, question);
    }
    return TRUE;
}

/* ---------------------------------------------------------------------------
 * The WebView sandbox check
 *
 * WebKitGTK 6.0 always runs its web content in a bubblewrap sandbox and has
 * no fallback: when bwrap cannot set up its user namespace, xdg-dbus-proxy
 * (started inside bwrap) exits and WebKit's g_error ends the app with
 * SIGTRAP (XDGDBusProxy.cpp, webkitgtk-2.54.4). Ubuntu 23.10 and later
 * restrict unprivileged user namespaces through AppArmor
 * (kernel.apparmor_restrict_unprivileged_userns), and on 24.04 nothing
 * exempts bwrap: every WebView app crashes at its first WebView unless an
 * AppArmor profile grants it userns. Ubuntu ships such profiles only for
 * apps at fixed paths (/etc/apparmor.d/epiphany); 25.04 and later also load
 * one for /usr/bin/bwrap itself.
 *
 * So before a WebView is created the host runs bwrap with the namespaces
 * and mounts WebKit's own container check uses (WTF/wtf/glib/Sandbox.cpp):
 * bwrap itself, never a bare unshare(), which 25.04's bwrap profile would
 * turn into a false alarm. When it fails, no WebView is created: a main
 * WebView's load reports launch_failed and is kept for a reload to retry, a
 * child WebView's creation fails, and the user gets one explanation. Where
 * AppArmor is the cause and an administrator can fix it, the explanation
 * offers to install a profile for this app's launch path and restart (as
 * Tauri's CEF AppImages do). The sandbox itself is never turned off.
 * ------------------------------------------------------------------------- */

enum {
    NATIVE_SDK_SANDBOX_UNCHECKED = 0,
    NATIVE_SDK_SANDBOX_READY,
    NATIVE_SDK_SANDBOX_BLOCKED,
};

/* Test seams (webview_sandbox_test.c): the bwrap, sysctl, apparmor_parser
 * and pkexec the host looks for (NULL: the system's), and hooks that take
 * the place of the dialogs and the restart. explain returns the choice the
 * user would make (1: Allow). */
typedef struct {
    const char *bwrap;
    const char *sysctl;
    const char *apparmor_parser;
    const char *pkexec;
    int (*explain)(native_sdk_gtk_host_t *host, const char *title, const char *detail, int installable);
    void (*install_failed)(native_sdk_gtk_host_t *host, int exit_code, const char *message);
    void (*relaunch)(native_sdk_gtk_host_t *host, char **argv);
} native_sdk_sandbox_seams_t;
static native_sdk_sandbox_seams_t native_sdk_sandbox_seams;

/* WebKit starts no bwrap of its own here: the user turned its sandbox off,
 * it spawns through Flatpak's portal, a Snap's confinement replaces it, or
 * (in a Podman or Toolbx container) WebKit runs this same check itself and
 * falls back. */
static int native_sdk_sandbox_not_bwrap(void) {
    const char *disabled = g_getenv("WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS");
    if (disabled && strcmp(disabled, "0") != 0) return 1;
    if (g_file_test("/.flatpak-info", G_FILE_TEST_EXISTS)) return 1;
    if (g_getenv("SNAP") && g_getenv("SNAP_NAME") && g_getenv("SNAP_REVISION")) return 1;
    if (g_file_test("/run/.containerenv", G_FILE_TEST_EXISTS)) return 1;
    return 0;
}

/* Runs bwrap as WebKit's container check does. Returns 1 when bwrap set up
 * its namespaces, or when there is no bwrap to try (WebKit's own build then
 * decides); otherwise 0, with bwrap's first line of output in *error. */
static int native_sdk_sandbox_probe(char **error) {
    *error = NULL;
    char *bwrap = native_sdk_sandbox_seams.bwrap ? g_strdup(native_sdk_sandbox_seams.bwrap)
        : g_file_test("/usr/bin/bwrap", G_FILE_TEST_IS_EXECUTABLE) ? g_strdup("/usr/bin/bwrap")
        : g_find_program_in_path("bwrap");
    if (!bwrap) return 1;
    char *argv[] = { bwrap, (char *)"--ro-bind", (char *)"/", (char *)"/", (char *)"--proc", (char *)"/proc", (char *)"--dev", (char *)"/dev", (char *)"--unshare-all", (char *)"--die-with-parent", (char *)"true", NULL };
    char *output = NULL;
    int status = 0;
    GError *spawn_error = NULL;
    const gboolean spawned = g_spawn_sync(NULL, argv, NULL, G_SPAWN_STDOUT_TO_DEV_NULL, NULL, NULL, NULL, &output, &status, &spawn_error);
    g_free(bwrap);
    if (!spawned) {
        g_clear_error(&spawn_error);
        g_free(output);
        return 1;
    }
    if (WIFEXITED(status) && WEXITSTATUS(status) == 0) {
        g_free(output);
        return 1;
    }
    char *line = output ? g_strstrip(g_strdup(output)) : NULL;
    if (line) {
        char *newline = strchr(line, '\n');
        if (newline) *newline = '\0';
    }
    if (line && line[0]) {
        *error = line;
    } else {
        g_free(line);
        *error = g_strdup_printf("bwrap exited with status %d", WIFEXITED(status) ? WEXITSTATUS(status) : -1);
    }
    g_free(output);
    return 0;
}

static int native_sdk_apparmor_restricts_userns(void) {
    const char *path = native_sdk_sandbox_seams.sysctl ? native_sdk_sandbox_seams.sysctl : "/proc/sys/kernel/apparmor_restrict_unprivileged_userns";
    char *contents = NULL;
    if (!g_file_get_contents(path, &contents, NULL, NULL)) return 0;
    const int restricted = contents[0] == '1';
    g_free(contents);
    return restricted;
}

/* The path the system starts this app from: the AppImage file the user
 * runs (its runtime sets APPIMAGE, and APPDIR to the mount this executable
 * lives in), else this executable. An AppArmor profile attaches to that
 * path, and every process the app starts inherits it. */
static char *native_sdk_launch_path(void) {
    char *self = g_file_read_link("/proc/self/exe", NULL);
    const char *appimage = g_getenv("APPIMAGE");
    const char *appdir = g_getenv("APPDIR");
    if (self && appimage && appdir && g_path_is_absolute(appimage) && appdir[0] == '/') {
        size_t appdir_len = strlen(appdir);
        while (appdir_len > 1 && appdir[appdir_len - 1] == '/') appdir_len--;
        if (appdir_len > 1 && strncmp(self, appdir, appdir_len) == 0 && self[appdir_len] == '/') {
            g_free(self);
            return g_strdup(appimage);
        }
    }
    return self;
}

/* The profile's name and file name: the bundle id, in the characters a
 * profile name and an /etc/apparmor.d file name both take. */
static char *native_sdk_apparmor_profile_name(const char *bundle_id) {
    GString *name = g_string_new("native-sdk.");
    const char *id = bundle_id && bundle_id[0] ? bundle_id : "app";
    for (const char *c = id; *c; c++) {
        const unsigned char ch = (unsigned char)*c;
        g_string_append_c(name, g_ascii_isalnum(ch) || ch == '.' || ch == '-' || ch == '_' ? (char)ch : '_');
    }
    return g_string_free(name, FALSE);
}

/* Whether a profile can carry the path literally: absolute, with none of
 * the characters AppArmor reads as quoting, globbing or variables, and no
 * control characters. The root script checks the same. */
static int native_sdk_apparmor_path_fits(const char *path) {
    if (!path || path[0] != '/') return 0;
    for (const unsigned char *ch = (const unsigned char *)path; *ch; ch++) {
        if (*ch < 0x20 || *ch == 0x7f || strchr("\"\\*?[]{}^@", *ch)) return 0;
    }
    return 1;
}

/* The profile that lets the sandbox start: Ubuntu's own shape for apps that
 * need user namespaces (/etc/apparmor.d/epiphany), a userns grant and no
 * other confinement, attached to the launch path. The root script writes
 * the same text itself; this copy is what stderr shows for installing by
 * hand. NULL when the path does not fit a profile. */
static char *native_sdk_apparmor_profile(const char *name, const char *path) {
    if (!name || !native_sdk_apparmor_path_fits(path)) return NULL;
    return g_strdup_printf(
        "# Lets the app at the path below start the sandbox its web content runs\n"
        "# in, under the restriction Ubuntu puts on unprivileged user namespaces.\n"
        "# Installed at an administrator's request. To remove it:\n"
        "#   sudo apparmor_parser -R /etc/apparmor.d/%s && sudo rm /etc/apparmor.d/%s\n"
        "abi <abi/4.0>,\n"
        "include <tunables/global>\n"
        "\n"
        "profile %s \"%s\" flags=(unconfined) {\n"
        "  userns,\n"
        "\n"
        "  include if exists <local/%s>\n"
        "}\n",
        name, name, name, path, name);
}

/* What pkexec runs as root, given only the profile's name ($1) and the
 * launch path ($2). It trusts nothing the user's processes could change:
 * it checks both arguments again, writes the profile itself into a file of
 * its own, finds apparmor_parser in the system's places, checks that the
 * profile parses (a broken one never lands where the system loads profiles
 * at boot), then installs and loads it. */
static const char native_sdk_apparmor_install_script[] =
    "set -e\n"
    "umask 022\n"
    "case \"$1\" in native-sdk.?*) ;; *) echo \"invalid profile name\" >&2; exit 64 ;; esac\n"
    "case \"$1\" in *[!A-Za-z0-9._-]*) echo \"invalid profile name\" >&2; exit 64 ;; esac\n"
    "case \"$2\" in /*) ;; *) echo \"invalid path\" >&2; exit 64 ;; esac\n"
    "case \"$2\" in *\\\"*|*\\\\*|*\\**|*\\?*|*\\[*|*\\]*|*\\{*|*\\}*|*\\^*|*@*|*[[:cntrl:]]*) echo \"invalid path\" >&2; exit 64 ;; esac\n"
    "parser=\n"
    "for candidate in /usr/sbin/apparmor_parser /sbin/apparmor_parser; do\n"
    "  if [ -x \"$candidate\" ]; then parser=$candidate; break; fi\n"
    "done\n"
    "[ -n \"$parser\" ] || { echo \"apparmor_parser not found\" >&2; exit 69; }\n"
    "dir=/etc/apparmor.d\n"
    "profile=$(mktemp)\n"
    "trap 'rm -f \"$profile\"' EXIT\n"
    "{\n"
    "  printf '%s\\n' '# Lets the app at the path below start the sandbox its web content runs'\n"
    "  printf '%s\\n' '# in, under the restriction Ubuntu puts on unprivileged user namespaces.'\n"
    "  printf '%s\\n' \"# Installed at an administrator's request. To remove it:\"\n"
    "  printf '#   sudo apparmor_parser -R /etc/apparmor.d/%s && sudo rm /etc/apparmor.d/%s\\n' \"$1\" \"$1\"\n"
    "  printf '%s\\n' 'abi <abi/4.0>,' 'include <tunables/global>' ''\n"
    "  printf 'profile %s \"%s\" flags=(unconfined) {\\n' \"$1\" \"$2\"\n"
    "  printf '%s\\n' '  userns,' ''\n"
    "  printf '  include if exists <local/%s>\\n' \"$1\"\n"
    "  printf '%s\\n' '}'\n"
    "} > \"$profile\"\n"
    "\"$parser\" --skip-kernel-load --skip-cache \"$profile\"\n"
    "install -m 0644 -o root -g root \"$profile\" \"$dir/$1\"\n"
    "\"$parser\" --replace \"$dir/$1\"\n";

static char *native_sdk_first_executable(const char *seam, const char *first, const char *second) {
    if (seam) return g_strdup(seam);
    if (g_file_test(first, G_FILE_TEST_IS_EXECUTABLE)) return g_strdup(first);
    if (g_file_test(second, G_FILE_TEST_IS_EXECUTABLE)) return g_strdup(second);
    return NULL;
}

/* The restart after an install: a shell holds the read end of a pipe whose
 * write end only this process keeps (close-on-exec), so it reads EOF once
 * this process has exited (a single-instance app would otherwise hand the
 * new launch to this one), then runs the launch path with this run's
 * arguments. */
static char **native_sdk_relaunch_argv(const char *launch_path, char **args) {
    GPtrArray *argv = g_ptr_array_new();
    g_ptr_array_add(argv, g_strdup("/bin/sh"));
    g_ptr_array_add(argv, g_strdup("-c"));
    g_ptr_array_add(argv, g_strdup("cat >/dev/null; exec \"$@\" </dev/null"));
    g_ptr_array_add(argv, g_strdup("sh"));
    g_ptr_array_add(argv, g_strdup(launch_path));
    for (char **arg = args; arg && *arg; arg++) g_ptr_array_add(argv, g_strdup(*arg));
    g_ptr_array_add(argv, NULL);
    return (char **)g_ptr_array_free(argv, FALSE);
}

/* This run's arguments after argv[0], from /proc/self/cmdline. */
static char **native_sdk_own_arguments(void) {
    char *contents = NULL;
    gsize length = 0;
    GPtrArray *args = g_ptr_array_new();
    if (g_file_get_contents("/proc/self/cmdline", &contents, &length, NULL)) {
        gsize start = strlen(contents) + 1;
        while (start < length) {
            g_ptr_array_add(args, g_strdup(contents + start));
            start += strlen(contents + start) + 1;
        }
    }
    g_free(contents);
    g_ptr_array_add(args, NULL);
    return (char **)g_ptr_array_free(args, FALSE);
}

typedef struct native_sdk_sandbox_fix {
    native_sdk_gtk_host_t *host; /* NULL once the host is destroyed */
    char *profile_name;
    char *launch_path;
    char *pkexec;
    int error_fd;
} native_sdk_sandbox_fix_t;

static void native_sdk_sandbox_fix_free(native_sdk_sandbox_fix_t *fix) {
    if (!fix) return;
    if (fix->host && fix->host->web_sandbox_fix == fix) fix->host->web_sandbox_fix = NULL;
    if (fix->error_fd >= 0) close(fix->error_fd);
    g_free(fix->profile_name);
    g_free(fix->launch_path);
    g_free(fix->pkexec);
    g_free(fix);
}

static const char *const native_sdk_sandbox_titles[] = { "\xe2\x80\x9c%s\xe2\x80\x9d can\xe2\x80\x99t show web content", "\xe2\x80\x9c%s\xe2\x80\x9d\xe6\x97\xa0\xe6\xb3\x95\xe6\x98\xbe\xe7\xa4\xba\xe7\xbd\x91\xe9\xa1\xb5\xe5\x86\x85\xe5\xae\xb9", "\xe3\x80\x8c%s\xe3\x80\x8d\xe7\x84\xa1\xe6\xb3\x95\xe9\xa1\xaf\xe7\xa4\xba\xe7\xb6\xb2\xe9\xa0\x81\xe5\x85\xa7\xe5\xae\xb9" };
static const char *const native_sdk_sandbox_apparmor_fix_details[] = { "Ubuntu\xe2\x80\x99s AppArmor settings keep the sandbox that protects web content from starting. An administrator can allow it for this app: Allow installs an AppArmor profile for %s, then restarts the app.", "Ubuntu \xe7\x9a\x84 AppArmor \xe8\xae\xbe\xe7\xbd\xae\xe9\x98\xbb\xe6\xad\xa2\xe4\xba\x86\xe4\xbf\x9d\xe6\x8a\xa4\xe7\xbd\x91\xe9\xa1\xb5\xe5\x86\x85\xe5\xae\xb9\xe7\x9a\x84\xe6\xb2\x99\xe7\xae\xb1\xe5\x90\xaf\xe5\x8a\xa8\xe3\x80\x82\xe7\xae\xa1\xe7\x90\x86\xe5\x91\x98\xe5\x8f\xaf\xe4\xbb\xa5\xe4\xb8\xba\xe8\xbf\x99\xe4\xb8\xaa\xe5\xba\x94\xe7\x94\xa8\xe6\x94\xbe\xe8\xa1\x8c\xef\xbc\x9a\xe7\x82\xb9\xe2\x80\x9c\xe5\x85\x81\xe8\xae\xb8\xe2\x80\x9d\xe4\xbc\x9a\xe4\xb8\xba %s \xe5\xae\x89\xe8\xa3\x85\xe4\xb8\x80\xe4\xbb\xbd AppArmor \xe9\x85\x8d\xe7\xbd\xae\xef\xbc\x8c\xe7\x84\xb6\xe5\x90\x8e\xe9\x87\x8d\xe6\x96\xb0\xe5\x90\xaf\xe5\x8a\xa8\xe5\xba\x94\xe7\x94\xa8\xe3\x80\x82", "Ubuntu \xe7\x9a\x84 AppArmor \xe8\xa8\xad\xe5\xae\x9a\xe9\x98\xbb\xe6\xad\xa2\xe4\xba\x86\xe4\xbf\x9d\xe8\xad\xb7\xe7\xb6\xb2\xe9\xa0\x81\xe5\x85\xa7\xe5\xae\xb9\xe7\x9a\x84\xe6\xb2\x99\xe7\xae\xb1\xe5\x95\x9f\xe5\x8b\x95\xe3\x80\x82\xe7\xae\xa1\xe7\x90\x86\xe5\x93\xa1\xe5\x8f\xaf\xe4\xbb\xa5\xe7\x82\xba\xe9\x80\x99\xe5\x80\x8b\xe6\x87\x89\xe7\x94\xa8\xe7\xa8\x8b\xe5\xbc\x8f\xe6\x94\xbe\xe8\xa1\x8c\xef\xbc\x9a\xe6\x8c\x89\xe3\x80\x8c\xe5\x85\x81\xe8\xa8\xb1\xe3\x80\x8d\xe6\x9c\x83\xe7\x82\xba %s \xe5\xae\x89\xe8\xa3\x9d\xe4\xb8\x80\xe4\xbb\xbd AppArmor \xe8\xa8\xad\xe5\xae\x9a\xe6\xaa\x94\xef\xbc\x8c\xe7\x84\xb6\xe5\xbe\x8c\xe9\x87\x8d\xe6\x96\xb0\xe5\x95\x9f\xe5\x8b\x95\xe6\x87\x89\xe7\x94\xa8\xe7\xa8\x8b\xe5\xbc\x8f\xe3\x80\x82" };
static const char *const native_sdk_sandbox_apparmor_manual_details[] = { "Ubuntu\xe2\x80\x99s AppArmor settings keep the sandbox that protects web content from starting. An administrator can allow it for this app with an AppArmor profile that lets it create user namespaces.", "Ubuntu \xe7\x9a\x84 AppArmor \xe8\xae\xbe\xe7\xbd\xae\xe9\x98\xbb\xe6\xad\xa2\xe4\xba\x86\xe4\xbf\x9d\xe6\x8a\xa4\xe7\xbd\x91\xe9\xa1\xb5\xe5\x86\x85\xe5\xae\xb9\xe7\x9a\x84\xe6\xb2\x99\xe7\xae\xb1\xe5\x90\xaf\xe5\x8a\xa8\xe3\x80\x82\xe7\xae\xa1\xe7\x90\x86\xe5\x91\x98\xe5\x8f\xaf\xe4\xbb\xa5\xe7\xbb\x99\xe8\xbf\x99\xe4\xb8\xaa\xe5\xba\x94\xe7\x94\xa8\xe5\xae\x89\xe8\xa3\x85\xe4\xb8\x80\xe4\xbb\xbd\xe5\x85\x81\xe8\xae\xb8\xe5\x88\x9b\xe5\xbb\xba\xe7\x94\xa8\xe6\x88\xb7\xe5\x91\xbd\xe5\x90\x8d\xe7\xa9\xba\xe9\x97\xb4\xe7\x9a\x84 AppArmor \xe9\x85\x8d\xe7\xbd\xae\xe6\x9d\xa5\xe6\x94\xbe\xe8\xa1\x8c\xe5\xae\x83\xe3\x80\x82", "Ubuntu \xe7\x9a\x84 AppArmor \xe8\xa8\xad\xe5\xae\x9a\xe9\x98\xbb\xe6\xad\xa2\xe4\xba\x86\xe4\xbf\x9d\xe8\xad\xb7\xe7\xb6\xb2\xe9\xa0\x81\xe5\x85\xa7\xe5\xae\xb9\xe7\x9a\x84\xe6\xb2\x99\xe7\xae\xb1\xe5\x95\x9f\xe5\x8b\x95\xe3\x80\x82\xe7\xae\xa1\xe7\x90\x86\xe5\x93\xa1\xe5\x8f\xaf\xe4\xbb\xa5\xe7\x82\xba\xe9\x80\x99\xe5\x80\x8b\xe6\x87\x89\xe7\x94\xa8\xe7\xa8\x8b\xe5\xbc\x8f\xe5\xae\x89\xe8\xa3\x9d\xe4\xb8\x80\xe4\xbb\xbd\xe5\x85\x81\xe8\xa8\xb1\xe5\xbb\xba\xe7\xab\x8b\xe4\xbd\xbf\xe7\x94\xa8\xe8\x80\x85\xe5\x91\xbd\xe5\x90\x8d\xe7\xa9\xba\xe9\x96\x93\xe7\x9a\x84 AppArmor \xe8\xa8\xad\xe5\xae\x9a\xe6\xaa\x94\xe4\xbe\x86\xe6\x94\xbe\xe8\xa1\x8c\xe5\xae\x83\xe3\x80\x82" };
static const char *const native_sdk_sandbox_other_details[] = { "This system doesn\xe2\x80\x99t let the app start the sandbox that protects web content: %s", "\xe8\xbf\x99\xe4\xb8\xaa\xe7\xb3\xbb\xe7\xbb\x9f\xe4\xb8\x8d\xe5\x85\x81\xe8\xae\xb8\xe5\xba\x94\xe7\x94\xa8\xe5\x90\xaf\xe5\x8a\xa8\xe4\xbf\x9d\xe6\x8a\xa4\xe7\xbd\x91\xe9\xa1\xb5\xe5\x86\x85\xe5\xae\xb9\xe7\x9a\x84\xe6\xb2\x99\xe7\xae\xb1\xef\xbc\x9a%s", "\xe9\x80\x99\xe5\x80\x8b\xe7\xb3\xbb\xe7\xb5\xb1\xe4\xb8\x8d\xe5\x85\x81\xe8\xa8\xb1\xe6\x87\x89\xe7\x94\xa8\xe7\xa8\x8b\xe5\xbc\x8f\xe5\x95\x9f\xe5\x8b\x95\xe4\xbf\x9d\xe8\xad\xb7\xe7\xb6\xb2\xe9\xa0\x81\xe5\x85\xa7\xe5\xae\xb9\xe7\x9a\x84\xe6\xb2\x99\xe7\xae\xb1\xef\xbc\x9a%s" };
static const char *const native_sdk_sandbox_failed_titles[] = { "The AppArmor profile wasn\xe2\x80\x99t installed.", "AppArmor \xe9\x85\x8d\xe7\xbd\xae\xe6\xb2\xa1\xe6\x9c\x89\xe5\xae\x89\xe8\xa3\x85\xe6\x88\x90\xe5\x8a\x9f\xe3\x80\x82", "AppArmor \xe8\xa8\xad\xe5\xae\x9a\xe6\xaa\x94\xe6\xb2\x92\xe6\x9c\x89\xe5\xae\x89\xe8\xa3\x9d\xe6\x88\x90\xe5\x8a\x9f\xe3\x80\x82" };
static const char *const native_sdk_sandbox_close_labels[] = { "Close", "\xe5\x85\xb3\xe9\x97\xad", "\xe9\x97\x9c\xe9\x96\x89" };
static const char *const native_sdk_sandbox_allow_labels[] = { "Allow\xe2\x80\xa6", "\xe5\x85\x81\xe8\xae\xb8\xe2\x80\xa6", "\xe5\x85\x81\xe8\xa8\xb1\xe2\x80\xa6" };

static GtkWindow *native_sdk_sandbox_dialog_parent(native_sdk_gtk_host_t *host) {
    for (int i = 0; host && i < host->window_count; i++) {
        GtkWindow *window = host->windows[i].gtk_window;
        if (window && gtk_widget_get_visible(GTK_WIDGET(window))) return window;
    }
    return NULL;
}

/* pkexec's last line of output: why the install failed. */
static char *native_sdk_read_last_line(int fd) {
    GString *text = g_string_new(NULL);
    char buffer[512];
    for (;;) {
        const ssize_t got = read(fd, buffer, sizeof(buffer));
        if (got > 0) {
            g_string_append_len(text, buffer, got);
            continue;
        }
        if (got < 0 && errno == EINTR) continue;
        break;
    }
    char *all = g_strstrip(g_string_free(text, FALSE));
    char *last = strrchr(all, '\n');
    char *line = g_strdup(last ? last + 1 : all);
    g_free(all);
    return line;
}

static void native_sdk_sandbox_relaunch(native_sdk_gtk_host_t *host, const char *launch_path) {
    char **args = native_sdk_own_arguments();
    char **argv = native_sdk_relaunch_argv(launch_path, args);
    g_strfreev(args);
    if (native_sdk_sandbox_seams.relaunch) {
        native_sdk_sandbox_seams.relaunch(host, argv);
        g_strfreev(argv);
        return;
    }
    GError *error = NULL;
    int hold_fd = -1;
    if (g_spawn_async_with_pipes(NULL, argv, NULL, G_SPAWN_DEFAULT, NULL, NULL, NULL, &hold_fd, NULL, NULL, &error)) {
        /* Kept open on purpose until this process exits: its EOF starts
         * the new launch. Never inherited by anything this process starts. */
        fcntl(hold_fd, F_SETFD, FD_CLOEXEC);
        native_sdk_gtk_stop(host);
    } else {
        fprintf(stderr, "native-sdk: could not restart the app: %s\n", error ? error->message : "unknown error");
        g_clear_error(&error);
    }
    g_strfreev(argv);
}

static void native_sdk_sandbox_install_done(GPid pid, gint wait_status, gpointer data) {
    native_sdk_sandbox_fix_t *fix = data;
    g_spawn_close_pid(pid);
    char *message = fix->error_fd >= 0 ? native_sdk_read_last_line(fix->error_fd) : g_strdup("");
    native_sdk_gtk_host_t *host = fix->host;
    const int exit_code = WIFEXITED(wait_status) ? WEXITSTATUS(wait_status) : -1;
    if (host && !host->did_shutdown) {
        if (exit_code == 0) {
            fprintf(stderr, "native-sdk: installed the AppArmor profile /etc/apparmor.d/%s; restarting\n", fix->profile_name);
            native_sdk_sandbox_relaunch(host, fix->launch_path);
        } else if (exit_code != 126) {
            /* 126: the administrator dismissed pkexec's prompt, a choice that
             * needs no answer. Everything else, 127 included (no
             * authorization agent, a refused password, pkexec's own errors),
             * failed after the user asked for the install. */
            if (!message[0]) {
                g_free(message);
                message = g_strdup_printf("exit status %d", exit_code);
            }
            fprintf(stderr, "native-sdk: installing the AppArmor profile failed: %s\n", message);
            if (native_sdk_sandbox_seams.install_failed) {
                native_sdk_sandbox_seams.install_failed(host, exit_code, message);
            } else {
                GtkAlertDialog *alert = gtk_alert_dialog_new("%s", native_sdk_sandbox_failed_titles[native_sdk_prompt_language()]);
                gtk_alert_dialog_set_detail(alert, message);
                gtk_alert_dialog_show(alert, native_sdk_sandbox_dialog_parent(host));
                g_object_unref(alert);
            }
        }
    }
    g_free(message);
    native_sdk_sandbox_fix_free(fix);
}

/* Allow: pkexec asks for an administrator's password and runs the install
 * script, which takes nothing but the profile's name and the launch path.
 * pkexec refuses a SHELL missing from /etc/shells, so it gets /bin/sh. */
static void native_sdk_sandbox_install(native_sdk_sandbox_fix_t *fix) {
    char *argv[] = { fix->pkexec, (char *)"/bin/sh", (char *)"-c", (char *)native_sdk_apparmor_install_script, (char *)"sh", fix->profile_name, fix->launch_path, NULL };
    char **env = g_environ_setenv(g_get_environ(), "SHELL", "/bin/sh", TRUE);
    GError *error = NULL;
    GPid pid = 0;
    const gboolean spawned = g_spawn_async_with_pipes(NULL, argv, env, G_SPAWN_DO_NOT_REAP_CHILD, NULL, NULL, &pid, NULL, NULL, &fix->error_fd, &error);
    g_strfreev(env);
    if (!spawned) {
        fprintf(stderr, "native-sdk: could not run pkexec: %s\n", error ? error->message : "unknown error");
        g_clear_error(&error);
        native_sdk_sandbox_fix_free(fix);
        return;
    }
    g_child_watch_add(pid, native_sdk_sandbox_install_done, fix);
}

static void native_sdk_sandbox_dialog_done(GObject *source, GAsyncResult *result, gpointer data) {
    native_sdk_sandbox_fix_t *fix = data;
    GError *error = NULL;
    const int choice = gtk_alert_dialog_choose_finish(GTK_ALERT_DIALOG(source), result, &error);
    g_clear_error(&error);
    if (choice == 1 && fix->host && !fix->host->did_shutdown) {
        native_sdk_sandbox_install(fix);
    } else {
        native_sdk_sandbox_fix_free(fix);
    }
}

/* The one explanation: on stderr always, with the profile to install by
 * hand where AppArmor is the cause, and in a dialog over the window that
 * asked, which offers the install when an administrator can do it (AppArmor
 * restricts user namespaces, the launch path exists and fits a profile, and
 * pkexec and apparmor_parser are in the system's places). */
static void native_sdk_explain_sandbox(native_sdk_gtk_host_t *host, GtkWindow *parent) {
    if (host->web_sandbox_explained) return;
    host->web_sandbox_explained = TRUE;
    const int language = native_sdk_prompt_language();
    const char *display = host->webview_display_name && host->webview_display_name[0] ? host->webview_display_name : (host->app_name ? host->app_name : "");
    const char *error = host->web_sandbox_error ? host->web_sandbox_error : "";
    const int apparmor = native_sdk_apparmor_restricts_userns();
    char *name = native_sdk_apparmor_profile_name(host->bundle_id);
    char *launch = native_sdk_launch_path();
    char *profile = apparmor && launch && g_file_test(launch, G_FILE_TEST_EXISTS) ? native_sdk_apparmor_profile(name, launch) : NULL;
    char *parser = profile ? native_sdk_first_executable(native_sdk_sandbox_seams.apparmor_parser, "/usr/sbin/apparmor_parser", "/sbin/apparmor_parser") : NULL;
    char *pkexec = parser ? native_sdk_first_executable(native_sdk_sandbox_seams.pkexec, "/usr/bin/pkexec", "/bin/pkexec") : NULL;
    const int installable = profile && parser && pkexec;

    fprintf(stderr, "native-sdk: the WebView sandbox cannot start, so no WebView is created: %s\n", error);
    if (apparmor) {
        fprintf(stderr, "native-sdk: Ubuntu's AppArmor restricts unprivileged user namespaces (kernel.apparmor_restrict_unprivileged_userns=1), which WebKitGTK's sandbox needs.\n");
        if (profile) {
            fprintf(stderr, "native-sdk: to allow this app, save this profile as /etc/apparmor.d/%s and load it with `sudo apparmor_parser -r /etc/apparmor.d/%s`:\n%s", name, name, profile);
        }
    }

    char *title = g_strdup_printf(native_sdk_sandbox_titles[language], display);
    char *detail = !apparmor ? g_strdup_printf(native_sdk_sandbox_other_details[language], error)
        : installable ? g_strdup_printf(native_sdk_sandbox_apparmor_fix_details[language], launch)
        : g_strdup(native_sdk_sandbox_apparmor_manual_details[language]);
    native_sdk_sandbox_fix_t *fix = NULL;
    if (installable) {
        fix = g_new0(native_sdk_sandbox_fix_t, 1);
        fix->host = host;
        fix->profile_name = g_strdup(name);
        fix->launch_path = g_strdup(launch);
        fix->pkexec = g_strdup(pkexec);
        fix->error_fd = -1;
        host->web_sandbox_fix = fix;
    }
    if (native_sdk_sandbox_seams.explain) {
        const int choice = native_sdk_sandbox_seams.explain(host, title, detail, installable);
        if (fix && choice == 1) native_sdk_sandbox_install(fix);
        else native_sdk_sandbox_fix_free(fix);
    } else {
        GtkAlertDialog *dialog = gtk_alert_dialog_new("%s", title);
        gtk_alert_dialog_set_detail(dialog, detail);
        if (fix) {
            const char *buttons[] = { native_sdk_sandbox_close_labels[language], native_sdk_sandbox_allow_labels[language], NULL };
            gtk_alert_dialog_set_buttons(dialog, buttons);
            gtk_alert_dialog_set_cancel_button(dialog, 0);
            gtk_alert_dialog_set_default_button(dialog, -1);
            gtk_alert_dialog_choose(dialog, parent, NULL, native_sdk_sandbox_dialog_done, fix);
        } else {
            const char *buttons[] = { native_sdk_sandbox_close_labels[language], NULL };
            gtk_alert_dialog_set_buttons(dialog, buttons);
            gtk_alert_dialog_show(dialog, parent);
        }
        g_object_unref(dialog);
    }
    g_free(title);
    g_free(detail);
    g_free(name);
    g_free(launch);
    g_free(profile);
    g_free(parser);
    g_free(pkexec);
}

/* Whether WebKit's sandbox can start. A passed check holds for the
 * process. A failed one is repeated only when recheck is set (a load, a
 * reload or a child WebView's creation, not every placement call): an
 * administrator who lifts the restriction with the sysctl helps the
 * running app on its next load; an installed profile helps only a new
 * process, as AppArmor attaches profiles when a program starts. */
static int native_sdk_web_sandbox_ready(native_sdk_gtk_host_t *host, GtkWindow *parent, int recheck) {
    if (!host || host->web_sandbox_state == NATIVE_SDK_SANDBOX_READY) return 1;
    if (host->web_sandbox_state == NATIVE_SDK_SANDBOX_BLOCKED && !recheck) return 0;
    char *error = NULL;
    if (native_sdk_sandbox_not_bwrap() || native_sdk_sandbox_probe(&error)) {
        host->web_sandbox_state = NATIVE_SDK_SANDBOX_READY;
        return 1;
    }
    host->web_sandbox_state = NATIVE_SDK_SANDBOX_BLOCKED;
    g_free(host->web_sandbox_error);
    host->web_sandbox_error = error;
    native_sdk_explain_sandbox(host, parent);
    return 0;
}

typedef struct {
    native_sdk_gtk_host_t *host;
    uint64_t window_id;
    guint source;
} native_sdk_sandbox_report_t;

static gboolean native_sdk_sandbox_report_idle(gpointer data) {
    native_sdk_sandbox_report_t *report = data;
    native_sdk_gtk_host_t *host = report->host;
    host->web_sandbox_reports = g_slist_remove(host->web_sandbox_reports, report);
    if (!host->did_shutdown && native_sdk_find_window(host, report->window_id)) {
        native_sdk_emit(host, (native_sdk_gtk_event_t){
            .kind = NATIVE_SDK_GTK_EVENT_WEBVIEW_PROCESS_GONE,
            .window_id = report->window_id,
            .view_label = "main",
            .view_label_len = 4,
            .timestamp_ns = native_sdk_gpu_timestamp_ns(),
            .process_gone_reason = NATIVE_SDK_GTK_PROCESS_LAUNCH_FAILED,
        });
    }
    g_free(report);
    return G_SOURCE_REMOVE;
}

/* A main WebView whose sandbox cannot start reports launch_failed, on the
 * next loop turn: the load that asked is a runtime call still in progress.
 * The runtime's recovery reloads it, which checks again, at most once
 * within its interval. */
static void native_sdk_report_sandbox_launch_failed(native_sdk_gtk_host_t *host, uint64_t window_id) {
    native_sdk_sandbox_report_t *report = g_new0(native_sdk_sandbox_report_t, 1);
    report->host = host;
    report->window_id = window_id;
    report->source = g_idle_add(native_sdk_sandbox_report_idle, report);
    host->web_sandbox_reports = g_slist_prepend(host->web_sandbox_reports, report);
}

static void native_sdk_release_web_sandbox(native_sdk_gtk_host_t *host) {
    for (GSList *item = host->web_sandbox_reports; item; item = item->next) {
        native_sdk_sandbox_report_t *report = item->data;
        g_source_remove(report->source);
        g_free(report);
    }
    g_slist_free(host->web_sandbox_reports);
    host->web_sandbox_reports = NULL;
    if (host->web_sandbox_fix) {
        host->web_sandbox_fix->host = NULL;
        host->web_sandbox_fix = NULL;
    }
    g_free(host->web_sandbox_error);
    host->web_sandbox_error = NULL;
}

/* A new WebView in this host's network session: a data-directory
 * override's own session when one is set (native_sdk_gtk_set_web_profile),
 * WebKit's default session otherwise. The session is construct-only. It
 * gets the app's WebView settings: developer extras follow the build's
 * inspection setting, swipe navigation and the zoom wheel the manifest.
 * WebKitGTK keeps developer extras and swipes off by default, and its own
 * pinch zoom stays as WebKitGTK has it. */
static WebKitWebView *native_sdk_new_web_view(native_sdk_gtk_host_t *host, WebKitUserContentManager *manager) {
    if (host && host->web_profile_root && !host->network_session) {
        char *data_dir = g_build_filename(host->web_profile_root, "data", NULL);
        char *cache_dir = g_build_filename(host->web_profile_root, "cache", NULL);
        host->network_session = webkit_network_session_new(data_dir, cache_dir);
        g_free(data_dir);
        g_free(cache_dir);
    }
    WebKitWebView *web_view = host && host->network_session
        ? WEBKIT_WEB_VIEW(g_object_new(WEBKIT_TYPE_WEB_VIEW,
            "user-content-manager", manager,
            "network-session", host->network_session,
            NULL))
        : WEBKIT_WEB_VIEW(g_object_new(WEBKIT_TYPE_WEB_VIEW,
            "user-content-manager", manager,
            NULL));
    WebKitSettings *settings = webkit_web_view_get_settings(web_view);
    webkit_settings_set_enable_developer_extras(settings, host && host->webview_inspection);
    webkit_settings_set_enable_back_forward_navigation_gestures(settings, host && host->webview_swipe_navigation);
    if (host) {
        g_signal_connect(web_view, "permission-request", G_CALLBACK(native_sdk_permission_request), host);
        native_sdk_follow_downloads(host, web_view);
    }
    if (host && host->webview_zoom) {
        GtkEventController *zoom_wheel = gtk_event_controller_scroll_new(GTK_EVENT_CONTROLLER_SCROLL_VERTICAL);
        gtk_event_controller_set_propagation_phase(zoom_wheel, GTK_PHASE_CAPTURE);
        g_signal_connect(zoom_wheel, "scroll", G_CALLBACK(native_sdk_webview_zoom_scroll), web_view);
        gtk_widget_add_controller(GTK_WIDGET(web_view), zoom_wheel);
    }
    return web_view;
}

/* The zero:// custom scheme lives on the WebKitWebContext (every WebView
 * this host creates shares the default context) and WebKit aborts on a
 * second registration, so the first WebView actually created — window
 * main or child, whichever an app reaches first — registers it and the
 * host-level flag makes every later creation a no-op. */
static void native_sdk_register_zero_scheme(native_sdk_gtk_host_t *host, WebKitWebView *web_view) {
    if (!host || host->scheme_registered || !web_view) return;
    WebKitWebContext *context = webkit_web_view_get_context(web_view);
    if (host->resources) {
        webkit_security_manager_register_uri_scheme_as_cors_enabled(webkit_web_context_get_security_manager(context), "zero");
    }
    webkit_web_context_register_uri_scheme(context, "zero", native_sdk_asset_scheme_request, host, NULL);
    host->scheme_registered = 1;
}

/* WebKit owns its pointer stream, so a press never reaches the runtime's
 * gpu_surface input seam. Observe without claiming the gesture and report
 * which WebView the press will focus; the runtime can then blur its canvas
 * sibling before WebKit receives the same event. */
static void native_sdk_webview_pointer_pressed(GtkGestureClick *gesture, int n_press, double x, double y, gpointer data) {
    (void)n_press;
    (void)x;
    (void)y;
    native_sdk_gtk_window_t *win = data;
    if (!win || !win->host) return;
    GtkWidget *widget = gtk_event_controller_get_widget(GTK_EVENT_CONTROLLER(gesture));
    const char *label = NULL;
    if (win->web_view && widget == GTK_WIDGET(win->web_view)) {
        label = "main";
    } else {
        for (int i = 0; i < win->webview_count; i++) {
            if (win->webviews[i].web_view && widget == GTK_WIDGET(win->webviews[i].web_view)) {
                label = win->webviews[i].label;
                break;
            }
        }
    }
    if (!label) return;
    native_sdk_emit(win->host, (native_sdk_gtk_event_t){
        .kind = NATIVE_SDK_GTK_EVENT_VIEW_FOCUSED,
        .window_id = win->id,
        .view_label = label,
        .view_label_len = strlen(label),
    });
}


/* A probe owns its original event and a WebView reference, never the Host's
 * manually freed window struct. Completion only uses a live matching root. */
typedef struct native_sdk_web_drag_state {
    GWeakRef window;
    uint64_t serial;
} native_sdk_web_drag_state_t;
typedef struct native_sdk_web_drag_probe {
    WebKitWebView *view;
    GdkEvent *event;
    uint64_t serial;
    int click_count;
    gint64 started_us;
    double zoom;
    graphene_rect_t bounds;
} native_sdk_web_drag_probe_t;
static void native_sdk_web_drag_state_free(gpointer data) {
    native_sdk_web_drag_state_t *state = data;
    g_weak_ref_clear(&state->window);
    g_free(state);
}
static void native_sdk_web_drag_invalidate(GtkWidget *widget, gpointer data) {
    (void)widget;
    ++((native_sdk_web_drag_state_t *)data)->serial;
}
static void native_sdk_web_drag_navigation(WebKitWebView *view, WebKitLoadEvent event, gpointer data) {
    (void)view;
    if (event == WEBKIT_LOAD_STARTED) ++((native_sdk_web_drag_state_t *)data)->serial;
}
static void native_sdk_web_drag_window_active(GtkWindow *window, GParamSpec *property, WebKitWebView *view) {
    (void)property;
    if (!gtk_window_is_active(window)) {
        native_sdk_web_drag_state_t *state = g_object_get_data(G_OBJECT(view), "native-sdk-window-drag");
        if (state) ++state->serial;
    }
}
static void native_sdk_web_drag_finished(GObject *object, GAsyncResult *result, gpointer data) {
    native_sdk_web_drag_probe_t *probe = data;
    GError *error = NULL;
    JSCValue *value = webkit_web_view_call_async_javascript_function_finish(WEBKIT_WEB_VIEW(object), result, &error);
    native_sdk_web_drag_state_t *state = g_object_get_data(G_OBJECT(probe->view), "native-sdk-window-drag");
    GtkWindow *window = state ? g_weak_ref_get(&state->window) : NULL;
    graphene_rect_t bounds;
    const gint64 elapsed_us = g_get_monotonic_time() - probe->started_us;
    if (!error && value && jsc_value_is_boolean(value) && jsc_value_to_boolean(value) &&
        state && state->serial == probe->serial && window && elapsed_us >= 0 && elapsed_us <= 250000 &&
        gtk_widget_get_root(GTK_WIDGET(probe->view)) == GTK_ROOT(window) &&
        gtk_widget_get_mapped(GTK_WIDGET(probe->view)) && gtk_window_is_active(window) &&
        webkit_web_view_get_zoom_level(probe->view) == probe->zoom &&
        gtk_widget_compute_bounds(GTK_WIDGET(probe->view), GTK_WIDGET(window), &bounds) &&
        graphene_rect_equal(&bounds, &probe->bounds)) {
        ++state->serial; /* Consume before system handoff; release is optional. */
        GdkSurface *surface = gtk_native_get_surface(GTK_NATIVE(window));
        if (surface && GDK_IS_TOPLEVEL(surface)) {
            if ((probe->click_count % 2) == 0) native_sdk_gtk_apply_titlebar_double_click(window);
            else {
                double x = 0, y = 0;
                gdk_event_get_position(probe->event, &x, &y);
                gdk_toplevel_begin_move(GDK_TOPLEVEL(surface), gdk_event_get_device(probe->event),
                    GDK_BUTTON_PRIMARY, x, y, gdk_event_get_time(probe->event));
            }
        }
    }
    if (window) g_object_unref(window);
    if (value) g_object_unref(value);
    if (error) g_error_free(error);
    gdk_event_unref(probe->event);
    g_object_unref(probe->view);
    g_free(probe);
}
static void native_sdk_web_drag_pressed(GtkGestureClick *gesture, int count, double x, double y, gpointer data) {
    native_sdk_web_drag_state_t *state = data;
    ++state->serial;
    if (gtk_gesture_single_get_current_button(GTK_GESTURE_SINGLE(gesture)) != GDK_BUTTON_PRIMARY) return;
    GtkWidget *widget = gtk_event_controller_get_widget(GTK_EVENT_CONTROLLER(gesture));
    GdkEvent *event = gtk_event_controller_get_current_event(GTK_EVENT_CONTROLLER(gesture));
    if (!widget || !event || !gdk_event_get_device(event)) return;
    const double zoom = webkit_web_view_get_zoom_level(WEBKIT_WEB_VIEW(widget));
    if (!(zoom > 0)) return;
    // GDK/Wayland timestamps have an undefined origin. Preserve that timestamp
    // solely for GDK's native handoff; expiry uses our own monotonic clock.
    const gint64 started_us = g_get_monotonic_time();
    GtkWindow *window = g_weak_ref_get(&state->window);
    graphene_rect_t bounds;
    const gboolean has_bounds = window && gtk_widget_compute_bounds(widget, GTK_WIDGET(window), &bounds);
    if (window) g_object_unref(window);
    if (!has_bounds) return;
    GVariantBuilder arguments;
    g_variant_builder_init(&arguments, G_VARIANT_TYPE_VARDICT);
    g_variant_builder_add(&arguments, "{sv}", "x", g_variant_new_double(x / zoom));
    g_variant_builder_add(&arguments, "{sv}", "y", g_variant_new_double(y / zoom));
    GVariant *values = g_variant_ref_sink(g_variant_builder_end(&arguments));
    native_sdk_web_drag_probe_t *probe = g_new0(native_sdk_web_drag_probe_t, 1);
    probe->view = g_object_ref(WEBKIT_WEB_VIEW(widget));
    probe->event = gdk_event_ref(event);
    probe->serial = state->serial;
    probe->click_count = count;
    probe->started_us = started_us;
    probe->zoom = zoom;
    probe->bounds = bounds;
    webkit_web_view_call_async_javascript_function(probe->view,
        "return typeof window.__nativeSdkWindowDragProbe === 'function' && window.__nativeSdkWindowDragProbe(x,y);",
        -1, values, NULL, NULL, NULL, native_sdk_web_drag_finished, probe);
    g_variant_unref(values);
}
static void native_sdk_web_drag_released(GtkGestureClick *gesture, int count, double x, double y, gpointer data) {
    (void)gesture; (void)count; (void)x; (void)y;
    ++((native_sdk_web_drag_state_t *)data)->serial;
}
static void native_sdk_web_drag_cancel(GtkGesture *gesture, GdkEventSequence *sequence, gpointer data) {
    (void)gesture; (void)sequence;
    ++((native_sdk_web_drag_state_t *)data)->serial;
}
static void native_sdk_install_webview_window_drag(native_sdk_gtk_window_t *win, WebKitWebView *view) {
    WebKitUserContentManager *manager = webkit_web_view_get_user_content_manager(view);
    WebKitUserScript *script = webkit_user_script_new(NATIVE_SDK_WINDOW_DRAG_SOURCE "(false);",
        WEBKIT_USER_CONTENT_INJECT_TOP_FRAME, WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START, NULL, NULL);
    webkit_user_content_manager_add_script(manager, script);
    webkit_user_script_unref(script);
    native_sdk_web_drag_state_t *state = g_new0(native_sdk_web_drag_state_t, 1);
    g_weak_ref_init(&state->window, win->gtk_window);
    g_object_set_data_full(G_OBJECT(view), "native-sdk-window-drag", state, native_sdk_web_drag_state_free);
    GtkGesture *click = gtk_gesture_click_new();
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(click), 0);
    gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(click), GTK_PHASE_CAPTURE);
    g_signal_connect(click, "pressed", G_CALLBACK(native_sdk_web_drag_pressed), state);
    g_signal_connect(click, "released", G_CALLBACK(native_sdk_web_drag_released), state);
    g_signal_connect(click, "cancel", G_CALLBACK(native_sdk_web_drag_cancel), state);
    gtk_widget_add_controller(GTK_WIDGET(view), GTK_EVENT_CONTROLLER(click));
    g_signal_connect_object(win->gtk_window, "notify::is-active", G_CALLBACK(native_sdk_web_drag_window_active), view, 0);
    g_signal_connect(view, "unmap", G_CALLBACK(native_sdk_web_drag_invalidate), state);
    g_signal_connect(view, "load-changed", G_CALLBACK(native_sdk_web_drag_navigation), state);
}

static void native_sdk_watch_webview_pointer_focus(native_sdk_gtk_window_t *win, WebKitWebView *web_view) {
    if (!win || !web_view) return;
    GtkGesture *click = gtk_gesture_click_new();
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(click), 0);
    gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(click), GTK_PHASE_CAPTURE);
    g_signal_connect(click, "pressed", G_CALLBACK(native_sdk_webview_pointer_pressed), win);
    gtk_widget_add_controller(GTK_WIDGET(web_view), GTK_EVENT_CONTROLLER(click));
}

/* Create-on-first-use for a window's main WebView (the AppKit host's
 * ensureMainWebViewForWindowId:). Pure peek reads (event emission,
 * bridge completion echoes, reorder passes, focus) keep checking
 * win->web_view and skip absent WebViews — a page that was never created
 * has no listeners to miss. Paths that MATERIALIZE web content (load,
 * frame/zoom/layer placement) ensure first, so webview-first apps behave
 * exactly as before while canvas-first apps never boot the out-of-process
 * WebKit stack (web + network helper processes) at all. */
/* WebKitGTK never reloads after a crash, an exceeded memory limit or a
 * termination by API (WebKitNavigationClient.cpp), and the view stays
 * blank. Report the exit for the view; the runtime decides whether to
 * reload it. */
static void native_sdk_web_process_terminated(WebKitWebView *web_view, WebKitWebProcessTerminationReason reason, gpointer data) {
    native_sdk_gtk_window_t *win = data;
    if (!win || !win->host || win->host->did_shutdown) return;
    const char *label = NULL;
    if (win->web_view == web_view) {
        label = "main";
    } else {
        for (int i = 0; i < win->webview_count; i++) {
            if (win->webviews[i].web_view == web_view) {
                label = win->webviews[i].label;
                break;
            }
        }
    }
    if (!label) return;
    native_sdk_gtk_webview_t *child = native_sdk_find_webview(win, label);
    if (child && child->loading) {
        child->loading = child->provisional = 0;
        native_sdk_emit_child_navigation(win, child);
    }
    int gone_reason = NATIVE_SDK_GTK_PROCESS_UNKNOWN;
    switch (reason) {
        case WEBKIT_WEB_PROCESS_CRASHED: gone_reason = NATIVE_SDK_GTK_PROCESS_CRASHED; break;
        case WEBKIT_WEB_PROCESS_EXCEEDED_MEMORY_LIMIT: gone_reason = NATIVE_SDK_GTK_PROCESS_OUT_OF_MEMORY; break;
        case WEBKIT_WEB_PROCESS_TERMINATED_BY_API: gone_reason = NATIVE_SDK_GTK_PROCESS_KILLED; break;
        default: break;
    }
    native_sdk_emit(win->host, (native_sdk_gtk_event_t){
        .kind = NATIVE_SDK_GTK_EVENT_WEBVIEW_PROCESS_GONE,
        .window_id = win->id,
        .view_label = label,
        .view_label_len = strlen(label),
        .timestamp_ns = native_sdk_gpu_timestamp_ns(),
        .process_gone_reason = gone_reason,
    });
}

static WebKitWebView *native_sdk_ensure_main_webview(native_sdk_gtk_window_t *win) {
    if (!win) return NULL;
    if (win->web_view) return win->web_view;
    if (!win->stack_root) return NULL;
    if (!native_sdk_web_sandbox_ready(win->host, win->gtk_window, 0)) return NULL;

    win->content_manager = webkit_user_content_manager_new();
    WebKitWebView *wv = native_sdk_new_web_view(win->host, win->content_manager);
    if (win->transparent) {
        GdkRGBA transparent_color = {0, 0, 0, 0};
        webkit_web_view_set_background_color(wv, &transparent_color);
    }
    win->web_view = wv;
    native_sdk_register_zero_scheme(win->host, wv);
    native_sdk_setup_bridge(win);
    g_signal_connect(wv, "decide-policy", G_CALLBACK(on_decide_policy), win);
    g_signal_connect(wv, "create", G_CALLBACK(on_webview_create), win);
    g_signal_connect(wv, "web-process-terminated", G_CALLBACK(native_sdk_web_process_terminated), win);
    native_sdk_watch_webview_pointer_focus(win, wv);
    if (win->window_drag_regions) native_sdk_install_webview_window_drag(win, wv);

    /* The overlay's main-child slot, where the eager create used to put
     * it: the overlay allocates its main child the full stack area on the
     * next layout pass, so materializing into an already-shown window
     * sizes correctly like any other GTK4 child insertion. The reorder
     * pass settles the sibling (paint) order among child views exactly
     * like any other webview mutation. */
    gtk_overlay_set_child(GTK_OVERLAY(win->stack_root), GTK_WIDGET(wv));
    native_sdk_reorder_overlays(win);
    return wv;
}
#endif /* NATIVE_SDK_HAS_WEBKITGTK */

static void native_sdk_apply_overlay_surface_options(native_sdk_gtk_window_t *win) {
    if (!win || !win->gtk_window) return;
    GtkWidget *widget = GTK_WIDGET(win->gtk_window);
    gtk_widget_realize(widget);
    GdkSurface *surface = gtk_native_get_surface(GTK_NATIVE(widget));
    if (!surface) return;

    if (win->click_through) {
        cairo_region_t *empty = cairo_region_create();
        gdk_surface_set_input_region(surface, empty);
        cairo_region_destroy(empty);
    }

    if (win->always_on_top) {
        /* GTK4 intentionally exposes no cross-compositor keep-above API.
         * Honor it on X11 through the standard EWMH state set before
         * map; Wayland compositors do not permit clients to demand this
         * level, so the diagnostic is explicit rather than a silent lie. */
        typedef unsigned long (*gdk_x11_surface_get_xid_fn)(GdkSurface *);
        typedef void *(*gdk_x11_display_get_xdisplay_fn)(GdkDisplay *);
        typedef unsigned long (*x_intern_atom_fn)(void *, const char *, int);
        typedef int (*x_change_property_fn)(void *, unsigned long, unsigned long, unsigned long, int, int, const unsigned char *, int);
        typedef int (*x_flush_fn)(void *);
        gdk_x11_surface_get_xid_fn get_xid = (gdk_x11_surface_get_xid_fn)dlsym(RTLD_DEFAULT, "gdk_x11_surface_get_xid");
        gdk_x11_display_get_xdisplay_fn get_xdisplay = (gdk_x11_display_get_xdisplay_fn)dlsym(RTLD_DEFAULT, "gdk_x11_display_get_xdisplay");
        x_intern_atom_fn intern_atom = (x_intern_atom_fn)dlsym(RTLD_DEFAULT, "XInternAtom");
        x_change_property_fn change_property = (x_change_property_fn)dlsym(RTLD_DEFAULT, "XChangeProperty");
        x_flush_fn flush = (x_flush_fn)dlsym(RTLD_DEFAULT, "XFlush");
        GdkDisplay *gdk_display = gdk_surface_get_display(surface);
        const char *display_type = G_OBJECT_TYPE_NAME(gdk_display);
        const int is_x11 = display_type && strstr(display_type, "X11") != NULL;
        if (is_x11 && get_xid && get_xdisplay && intern_atom && change_property && flush) {
            void *display = get_xdisplay(gdk_display);
            const unsigned long xid = get_xid(surface);
            const unsigned long state = intern_atom(display, "_NET_WM_STATE", 0);
            const unsigned long above = intern_atom(display, "_NET_WM_STATE_ABOVE", 0);
            change_property(display, xid, state, 4 /* XA_ATOM */, 32, 0 /* PropModeReplace */, (const unsigned char *)&above, 1);
            flush(display);
        } else {
            fprintf(stderr, "native-sdk: always_on_top is unavailable on this Linux compositor (Wayland does not expose a reliable client-controlled topmost window level)\n");
        }
    }
}

/* A later launch handed to this process (manifest single_instance) may
 * carry the launcher's activation token: the xdg-activation token on
 * Wayland, the startup-notification id on X11. Handing it to the window
 * right before a present lets the compositor raise the window for the
 * launch the user just made. Without it, GNOME on Wayland only shows
 * "App is ready". An X11 window manager refuses the raise once the user
 * has worked in another window since their last input to this app. In
 * both cases the launcher's busy feedback lasts until the compositor
 * times the launch out. The compositor still decides: mutter raises the
 * window only for a launch made from user input. Only presenting paths
 * call this, since a passive show must not activate, and each call
 * consumes the token whether or not it is used.
 *
 * GTK applies the id to a mapped window at once (xdg_activation_v1_activate
 * on Wayland; the id's user time, _NET_STARTUP_ID and the startup "remove"
 * on X11) and to an unmapped window when it maps. The present that
 * follows hands the id to GDK once more and clears it, so it never
 * outlives this present; the repeat names an ended launch, which mutter
 * ignores. */
static void native_sdk_apply_activation_token(native_sdk_gtk_window_t *win) {
    native_sdk_gtk_host_t *host = win->host;
    if (!host || !host->take_activation_token) return;
    uint8_t token[NATIVE_SDK_GTK_ACTIVATION_TOKEN_CAPACITY];
    const size_t len = host->take_activation_token(token, sizeof(token));
    if (len == 0 || len >= sizeof(token)) return;
    token[len] = 0;
    gtk_window_set_startup_id(win->gtk_window, (const char *)token);
}

static void native_sdk_show_window_implicit(native_sdk_gtk_window_t *win) {
    if (!win || !win->gtk_window) return;
    if (win->activate_on_show) {
        gtk_window_present(win->gtk_window);
    } else {
        gtk_widget_set_visible(GTK_WIDGET(win->gtk_window), TRUE);
    }
    win->shown = 1;
    win->shown_once = 1;
}

static void native_sdk_cancel_deferred_show(native_sdk_gtk_window_t *win) {
    if (!win || !win->deferred_show_source) return;
    g_source_remove(win->deferred_show_source);
    win->deferred_show_source = 0;
}

static gboolean native_sdk_deferred_show_timeout(gpointer data) {
    native_sdk_gtk_window_t *win = data;
    if (!win) return G_SOURCE_REMOVE;
    win->deferred_show_source = 0;
    if (!win->gtk_window || win->shown) return G_SOURCE_REMOVE;
    /* This is the wedged-renderer safety path: map the GTK window even
     * though the first canvas present never arrived. */
    native_sdk_show_window_implicit(win);
    native_sdk_emit_window_frame(win->host, win, 1);
    return G_SOURCE_REMOVE;
}

static void native_sdk_ensure_transparent_css(native_sdk_gtk_host_t *host) {
    if (!host || host->transparent_css_provider) return;
    GdkDisplay *display = gdk_display_get_default();
    if (!display) return;

    GtkCssProvider *provider = gtk_css_provider_new();
#if GTK_CHECK_VERSION(4, 12, 0)
    gtk_css_provider_load_from_string(provider, ".native-sdk-transparent { background-color: transparent; }");
#else
    gtk_css_provider_load_from_data(provider, ".native-sdk-transparent { background-color: transparent; }", -1);
#endif
    gtk_style_context_add_provider_for_display(display, GTK_STYLE_PROVIDER(provider), GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    host->transparent_css_display = g_object_ref(display);
    host->transparent_css_provider = provider;
}

static native_sdk_gtk_window_t *native_sdk_create_window_internal(native_sdk_gtk_host_t *host, uint64_t window_id, const char *title, const char *label, double x, double y, double width, double height, int restore_frame, int initial_placement, int restore_policy, int resizable, int titlebar_style, double min_width, double min_height, int show_policy, uint32_t window_flags) {
    if (native_sdk_find_window(host, window_id)) return NULL;

    int slot = -1;
    for (int i = 0; i < host->window_count; i++) {
        if (!host->windows[i].gtk_window) {
            slot = i;
            break;
        }
    }
    if (slot < 0) {
        if (host->window_count >= NATIVE_SDK_MAX_WINDOWS) return NULL;
        slot = host->window_count++;
    }

    native_sdk_gtk_window_t *win = &host->windows[slot];
    memset(win, 0, sizeof(*win));
    win->id = window_id;
    win->host = host;
    (void)restore_frame;
    (void)restore_policy;
    win->x = initial_placement != 2 ? x : 0;
    win->y = initial_placement != 2 ? y : 0;
    win->label = native_sdk_strndup(label && label[0] ? label : "main", strlen(label && label[0] ? label : "main"));
    win->title = native_sdk_strndup(title && title[0] ? title : host->app_name, strlen(title && title[0] ? title : host->app_name));
    win->transparent = (window_flags & (1u << 0)) != 0;
    win->always_on_top = (window_flags & (1u << 1)) != 0;
    win->click_through = (window_flags & (1u << 2)) != 0;
    win->activate_on_show = (window_flags & (1u << 3)) == 0;
    win->window_drag_regions = (window_flags & (1u << 5)) != 0;
    win->show_on_first_present = show_policy == 1;
    win->policy_hidden = show_policy == 2;
    if (!win->label || !win->title) {
        free(win->label);
        free(win->title);
        memset(win, 0, sizeof(*win));
        return NULL;
    }

    win->gtk_window = GTK_WINDOW(gtk_application_window_new(host->app));
    if (win->transparent) {
        native_sdk_ensure_transparent_css(host);
        gtk_widget_add_css_class(GTK_WIDGET(win->gtk_window), "native-sdk-transparent");
    }
    gtk_window_set_title(win->gtk_window, win->title);
    gtk_window_set_resizable(win->gtk_window, resizable ? TRUE : FALSE);
    /* The hidden titlebar styles are client-side decorations, never an
     * undecorated window: a real GtkHeaderBar titlebar keeps the
     * desktop-themed close/minimize/maximize buttons, the system drag
     * and double-click conventions, and the compositor's shadows and
     * resize borders all genuine. The app's canvas stays the full
     * client area below the bar; the bar carries only the window
     * controls. */
    if (titlebar_style == 3) {
        /* Chromeless (titlebar_style 3): NO chrome at all — the
         * undecorated window the hidden styles deliberately are not. No
         * header bar, no themed buttons; the explicit opt-in for
         * fully-skinned apps that draw their own working window
         * controls, and the drag channel (gdk_toplevel_begin_move)
         * works without decorations. */
        gtk_window_set_decorated(win->gtk_window, FALSE);
    } else if (titlebar_style >= 1) {
        GtkWidget *bar = gtk_header_bar_new();
        /* Explicit GtkWindowControls at both ends instead of the header
         * bar's built-in title buttons: the same themed clusters GTK
         * itself would compose, but as addressable children the chrome
         * channel can measure. Each cluster renders its half of the
         * user's gtk-decoration-layout setting (the part before the
         * colon fills the start side, the part after fills the end
         * side), so button side and order follow the desktop and update
         * live when the user changes the setting; a side with no
         * entries renders empty. */
        gtk_header_bar_set_show_title_buttons(GTK_HEADER_BAR(bar), FALSE);
        win->window_controls_start = gtk_window_controls_new(GTK_PACK_START);
        win->window_controls_end = gtk_window_controls_new(GTK_PACK_END);
        gtk_header_bar_pack_start(GTK_HEADER_BAR(bar), win->window_controls_start);
        gtk_header_bar_pack_end(GTK_HEADER_BAR(bar), win->window_controls_end);
        /* Hidden styles hide the title text (the AppKit host's
         * NSWindowTitleHidden): the app's own header owns the visible
         * title. An empty title widget keeps the band's center clear. */
        gtk_header_bar_set_title_widget(GTK_HEADER_BAR(bar), gtk_label_new(NULL));
        if (titlebar_style == 2) {
            gtk_widget_set_size_request(bar, -1, NATIVE_SDK_GTK_TALL_TITLEBAR_PX);
        }
        gtk_window_set_titlebar(win->gtk_window, bar);
        win->header_bar = bar;
        /* The canvas's first resize can fire in the same layout pass
         * that allocates the bar, BEFORE the bar has its geometry — the
         * chrome query answered then carries the band height (a measure)
         * but no control clusters yet. Nudge a re-query once the bar is
         * mapped and laid out, the way the AppKit host re-emits resizes
         * off its settled contentLayoutRect. */
        g_signal_connect(bar, "map", G_CALLBACK(native_sdk_on_header_bar_mapped), win->host);
    }

    /* The window's main WebView is NOT created here: it materializes on
     * first use (native_sdk_ensure_main_webview), because instantiating
     * a WebKitWebView boots the whole out-of-process WebKit stack — web
     * and network helper processes — that a canvas-first app would carry
     * forever under a view it never shows. */
    win->root_box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    /* Declared content min-size floor: the size request on the content
     * box floors user resizes without inflating the default size (the
     * AppKit side expresses the same floor as contentMinSize). Axes
     * <= 0 keep the natural minimum. */
    if (min_width > 0 || min_height > 0) {
        gtk_widget_set_size_request(win->root_box,
                                    min_width > 0 ? (int)min_width : -1,
                                    min_height > 0 ? (int)min_height : -1);
    }
    win->menu_bar = gtk_popover_menu_bar_new_from_model(host->menu_model);
    gtk_widget_set_visible(win->menu_bar, host->menu_model != NULL);
    gtk_box_append(GTK_BOX(win->root_box), win->menu_bar);

    /* The overlay expands to fill the window on its own (hexpand/vexpand
     * on an expanding box slot), so it needs no main child to claim the
     * stack area — the lazy WebView slots in later without a relayout of
     * anything else. */
    win->stack_root = gtk_overlay_new();
    gtk_widget_set_hexpand(win->stack_root, TRUE);
    gtk_widget_set_vexpand(win->stack_root, TRUE);
    gtk_box_append(GTK_BOX(win->root_box), win->stack_root);
    gtk_window_set_child(win->gtk_window, win->root_box);
    native_sdk_install_file_drop_target(win);

    /* The requested size is the CONTENT size; GTK's default size is the
     * whole window's, so add the measured chrome (realizing first: that
     * is when GTK settles client-side decorations and gives a standard
     * window that needs one its default titlebar). A maximized open
     * (window_flags bit 6) is then asked for over that normal size,
     * before the window is mapped in any show mode, so Unmaximize
     * returns to it. Both precede the handlers below, and the placement
     * seed is creation's settle point: nothing is emitted for a window
     * the runtime has not been handed yet. */
    gtk_widget_realize(GTK_WIDGET(win->gtk_window));
    native_sdk_window_measure_chrome(win, (int)width);
    gtk_window_set_default_size(win->gtk_window, (int)width + win->chrome_width, (int)height + win->chrome_height);
    if ((window_flags & (1u << 6)) != 0 && resizable) gtk_window_maximize(win->gtk_window);
    native_sdk_settle_window_placement(win);

    g_signal_connect(win->gtk_window, "notify::default-width", G_CALLBACK(on_resize), win);
    g_signal_connect(win->gtk_window, "notify::default-height", G_CALLBACK(on_resize), win);
    g_signal_connect(win->gtk_window, "notify::maximized", G_CALLBACK(on_maximized_changed), win);
    g_signal_connect(win->gtk_window, "notify::is-active", G_CALLBACK(on_focus), win);
    g_signal_connect(win->gtk_window, "close-request", G_CALLBACK(on_close_request), win);
    GtkEventController *shortcut_controller = gtk_event_controller_key_new();
    gtk_event_controller_set_propagation_phase(shortcut_controller, GTK_PHASE_CAPTURE);
    g_signal_connect(shortcut_controller, "key-pressed", G_CALLBACK(on_shortcut_key_pressed), win);
    gtk_widget_add_controller(GTK_WIDGET(win->gtk_window), shortcut_controller);

    native_sdk_apply_overlay_surface_options(win);
    if (win->show_on_first_present) {
        win->deferred_show_source = g_timeout_add(1000, native_sdk_deferred_show_timeout, win);
    }

    return win;
}

static void on_activate(GtkApplication *app, gpointer data) {
    (void)app;
    native_sdk_gtk_host_t *host = data;

    native_sdk_gtk_window_t *win = native_sdk_create_window_internal(
        host, 1, host->window_title, host->window_label,
        host->init_x, host->init_y,
        host->init_width > 0 ? host->init_width : 720,
        host->init_height > 0 ? host->init_height : 480,
        host->restore_frame, host->initial_placement, host->restore_policy,
        host->init_resizable, host->init_titlebar_style,
        host->init_min_width, host->init_min_height,
        host->init_show_policy, host->init_window_flags);
    if (!win) return;

    if (!win->show_on_first_present && !win->policy_hidden) native_sdk_show_window_implicit(win);
    native_sdk_emit_app_active_if_changed(host);

    native_sdk_emit(host, (native_sdk_gtk_event_t){ .kind = NATIVE_SDK_GTK_EVENT_START });
    native_sdk_emit_appearance(host);
    native_sdk_watch_appearance(host);
    native_sdk_emit_resize(host, win);
    native_sdk_emit_window_frame(host, win, 1);

    host->frame_timer = g_timeout_add(16, native_sdk_frame_tick, host);
}

/* Notifications go to the freedesktop notification server (GNOME Shell
 * runs one too). GLib would otherwise pick GNOME Shell's
 * org.gtk.Notifications whenever that name has an owner, and that path
 * cannot serve this host:
 * - the Shell delivers a click by calling ActivateAction on the bus name
 *   that equals the app id, which a non-unique application never owns
 *   (see native_sdk_gtk_create), so the click is lost;
 * - the Shell rejects a notification whose app id has no installed
 *   <app-id>.desktop (INVALID_APP), and GLib does not read the reply, so
 *   development runs lose the notification itself.
 * The freedesktop backend hands each click back to the process that
 * showed the notification. Its desktop-entry hint still lets the Shell
 * show an installed entry's name and icon. This is GLib's own
 * GNOTIFICATION_BACKEND switch: a value the user set wins, and sandboxed
 * apps keep the portal. GLib reads it when the app sends its first
 * notification; it is set here, before GTK starts its threads. */
static void native_sdk_choose_notification_backend(void) {
    if (g_getenv("GNOTIFICATION_BACKEND")) return;
    if (g_file_test("/.flatpak-info", G_FILE_TEST_EXISTS) || g_getenv("SNAP")) return;
    g_setenv("GNOTIFICATION_BACKEND", "freedesktop", FALSE);
}

native_sdk_gtk_host_t *native_sdk_gtk_create(
    const char *app_name, size_t app_name_len,
    const char *window_title, size_t window_title_len,
    const char *bundle_id, size_t bundle_id_len,
    const char *icon_path, size_t icon_path_len,
    const char *window_label, size_t window_label_len,
    double x, double y, double width, double height,
    int restore_frame, int initial_placement, int restore_policy,
    int resizable, int titlebar_style,
    double min_width, double min_height, int show_policy,
    uint32_t window_flags)
{
    native_sdk_gtk_host_t *host = calloc(1, sizeof(native_sdk_gtk_host_t));
    if (!host) return NULL;

    host->app_name = app_name_len > 0 ? native_sdk_strndup(app_name, app_name_len) : native_sdk_strndup("native-sdk", 11);
    host->window_title = window_title_len > 0 ? native_sdk_strndup(window_title, window_title_len) : native_sdk_strndup(host->app_name, strlen(host->app_name));
    host->bundle_id = bundle_id_len > 0 ? native_sdk_strndup(bundle_id, bundle_id_len) : native_sdk_strndup("dev.native_sdk.app", 19);
    host->icon_path = icon_path_len > 0 ? native_sdk_strndup(icon_path, icon_path_len) : NULL;
    host->window_label = window_label_len > 0 ? native_sdk_strndup(window_label, window_label_len) : native_sdk_strndup("main", 4);
    host->init_x = x;
    host->init_y = y;
    host->init_width = width;
    host->init_height = height;
    host->restore_frame = restore_frame;
    host->initial_placement = initial_placement;
    host->restore_policy = restore_policy;
    host->init_resizable = resizable;
    host->init_titlebar_style = titlebar_style;
    host->init_min_width = min_width;
    host->init_min_height = min_height;
    host->init_show_policy = show_policy;
    host->init_window_flags = window_flags;

    host->allowed_origins = NULL;
    host->allowed_origins_count = 0;
    host->allowed_external_urls = NULL;
    host->allowed_external_urls_count = 0;

    native_sdk_choose_notification_backend();
    /* Non-unique: every launch runs as its own process. GApplication's
     * default uniqueness would fold each later launch of the bundle id
     * into the first process and drop its arguments, whatever its data
     * directory. Ownership is the SDK's: the manifest's single_instance
     * claims the launch's data directory before GTK starts. The app id
     * still names the windows, so the shell matches them to the installed
     * <app-id>.desktop. */
    host->app = gtk_application_new(host->bundle_id, G_APPLICATION_NON_UNIQUE);

    return host;
}

void native_sdk_gtk_destroy(native_sdk_gtk_host_t *host) {
    if (!host) return;
    native_sdk_set_web_resource(host, NULL);
    /* Retire the audio pipeline (and cancel its cache download) before
     * anything else goes away; everything runs on this thread. */
    native_sdk_audio_release(host, 1);
    native_sdk_detach_dialogs(host);
#if NATIVE_SDK_HAS_WEBKITGTK
    native_sdk_detach_downloads(host);
    native_sdk_release_web_sandbox(host);
#endif
    if (host->dialog_wake_source) g_source_remove(host->dialog_wake_source);
    if (host->frame_timer) g_source_remove(host->frame_timer);
    /* A stop turn still queued at teardown (the loop quit before the
     * idle ran) must not fire into freed memory. */
    if (host->stop_idle_source) {
        g_source_remove(host->stop_idle_source);
        host->stop_idle_source = 0;
    }
    for (int i = 0; i < NATIVE_SDK_MAX_TIMERS; i++) {
        if (host->timers[i].in_use && host->timers[i].source) g_source_remove(host->timers[i].source);
        host->timers[i].in_use = 0;
    }
    /* Before the windows go: an open context menu's popover is owned by
     * a widget inside one of them, and the state's weak pointers must
     * be unhooked while the objects are still alive. Then drain the
     * pending-teardown list: a superseded menu's deferred teardown idle
     * still captures its state (and this host) raw, so each pending
     * source is removed and its state freed inline — the weak pointers
     * only cover the WIDGETS dying first; the host dying is covered
     * here. Cancelling swallows the superseded request's owed dismissal
     * event, which is correct: the runtime that would gate on that
     * token is being torn down with the host. */
    if (host->context_menu) native_sdk_context_menu_free(host->context_menu);
    while (host->context_menu_teardowns) native_sdk_context_menu_free(host->context_menu_teardowns);
    for (int i = 0; i < host->window_count; i++) {
        native_sdk_clear_window(&host->windows[i]);
    }
    if (host->transparent_css_provider) {
        gtk_style_context_remove_provider_for_display(
            host->transparent_css_display,
            GTK_STYLE_PROVIDER(host->transparent_css_provider));
        g_object_unref(host->transparent_css_provider);
        g_object_unref(host->transparent_css_display);
    }
    if (host->app && g_action_map_lookup_action(
            G_ACTION_MAP(host->app), native_sdk_notification_action_name)) {
        g_action_map_remove_action(
            G_ACTION_MAP(host->app), native_sdk_notification_action_name);
    }
    g_object_unref(host->app);
#if NATIVE_SDK_HAS_WEBKITGTK
    if (host->network_session) g_object_unref(host->network_session);
#endif
    free(host->web_profile_root);
    free(host->webview_display_name);
    free(host->app_name);
    free(host->window_title);
    free(host->bundle_id);
    free(host->icon_path);
    free(host->window_label);
    native_sdk_free_string_list(host->allowed_origins, host->allowed_origins_count);
    native_sdk_free_string_list(host->allowed_external_urls, host->allowed_external_urls_count);
    native_sdk_clear_shortcuts(host);
    native_sdk_clear_menu_actions(host);
    if (host->menu_model) g_object_unref(host->menu_model);
    free(host);
}

/* The web profile the app resolved at startup (app_dirs.AppData), set
 * right after create and before any WebView. Only an isolated profile (a
 * data-directory override root) changes anything: by default WebKitGTK
 * keeps its default network session and directories. */
void native_sdk_gtk_set_web_profile(native_sdk_gtk_host_t *host, const char *path, size_t path_len, int isolated) {
    if (!host || host->web_profile_root) return;
    if (!isolated || !path || path_len == 0) return;
    host->web_profile_root = native_sdk_strndup(path, path_len);
}

/* The app's WebView settings, handed over right after create, before any
 * WebView exists: whether the build allows inspection, and the manifest's
 * zoom and swipe navigation. */
void native_sdk_gtk_set_webview_features(native_sdk_gtk_host_t *host, int inspection, int zoom, int swipe_navigation) {
    if (!host) return;
    host->webview_inspection = inspection != 0;
    host->webview_zoom = zoom != 0;
    host->webview_swipe_navigation = swipe_navigation != 0;
}

/* The manifest's webview.downloads and webview.permissions, handed over
 * with the features, and the app's name for the permission prompt. An
 * unknown value asks. */
void native_sdk_gtk_set_webview_policies(native_sdk_gtk_host_t *host, int downloads, int camera, int microphone, int geolocation, int notifications, int clipboard_read, const char *display_name, size_t display_name_len) {
    if (!host) return;
    host->webview_downloads = downloads == NATIVE_SDK_DOWNLOADS_FOLDER || downloads == NATIVE_SDK_DOWNLOADS_DENY ? downloads : NATIVE_SDK_DOWNLOADS_ASK;
    const int permissions[] = { camera, microphone, geolocation, notifications, clipboard_read };
    for (int i = 0; i < 5; i++) {
        const int value = permissions[i];
        host->webview_permissions[i] = value == NATIVE_SDK_PERMISSION_ALLOW || value == NATIVE_SDK_PERMISSION_DENY ? value : NATIVE_SDK_PERMISSION_ASK;
    }
    free(host->webview_display_name);
    host->webview_display_name = display_name && display_name_len > 0 ? native_sdk_strndup(display_name, display_name_len) : NULL;
}

void native_sdk_gtk_run(native_sdk_gtk_host_t *host, native_sdk_gtk_event_callback_t callback, void *context) {
    host->callback = callback;
    host->callback_context = context;
    g_signal_connect(host->app, "activate", G_CALLBACK(on_activate), host);
    g_application_run(G_APPLICATION(host->app), 0, NULL);
}

/* Runs on the GLib main loop: the quit verb's deferred stop turn. The
 * same emitShutdown-then-quit the last window's close-request runs,
 * just one loop turn later (see native_sdk_gtk_stop). */
static gboolean native_sdk_stop_idle(gpointer data) {
    native_sdk_gtk_host_t *host = data;
    /* This turn is running: clear the tracked id FIRST, so the source
     * cannot be double-removed (destroy) or wrongly treated as still
     * pending (a re-quit during the shutdown dispatch below). */
    host->stop_idle_source = 0;
    if (!host->did_shutdown) {
        /* The quit closes no window, so their placements are settled
         * here, while the runtime still persists frame events. */
        native_sdk_settle_all_window_placements(host);
    }
    /* Checked again: a frame event the settle emitted may have closed
     * the last window, whose close already emitted the shutdown. */
    if (!host->did_shutdown) {
        host->did_shutdown = 1;
        native_sdk_emit(host, (native_sdk_gtk_event_t){ .kind = NATIVE_SDK_GTK_EVENT_SHUTDOWN });
    }
    if (host->frame_timer) {
        g_source_remove(host->frame_timer);
        host->frame_timer = 0;
    }
    g_application_quit(G_APPLICATION(host->app));
    return G_SOURCE_REMOVE;
}

void native_sdk_gtk_stop(native_sdk_gtk_host_t *host) {
    /* Queued, never synchronous: this stop is the quit verb's landing
     * point, and the verb arrives MID DISPATCH (a menu command's
     * update returned it), so a synchronous SHUTDOWN emit would nest
     * the shutdown dispatch inside the requesting command's — the
     * session recorder commits nested events innermost-first and seals
     * the journal on shutdown, so the nested seal drops the command
     * record and replay diverges. The idle hop (the same seam the wake
     * and frame-request paths ride) emits the identical
     * emitShutdown + quit on the next loop turn, after the requesting
     * dispatch has committed; g_application_run keeps pumping until
     * the queued g_application_quit lands, so a quit that is the last
     * thing an app ever does still exits promptly.
     *
     * Exactly-once hygiene: once the shutdown has emitted there is
     * nothing left to stop, and while a stop turn is already queued a
     * second request coalesces into it — a second bare g_idle_add
     * (the shutdown handler's error path can request one) would leave
     * an untracked source holding this host after the loop quits and
     * the host is freed. The pending source id is tracked on the host
     * (stop_idle_source, cleared by the idle itself) and removed at
     * native_sdk_gtk_destroy. */
    if (host->did_shutdown || host->stop_idle_source) return;
    host->stop_idle_source = g_idle_add(native_sdk_stop_idle, host);
}

/* Runs on the GLib main loop: emit the wake event there, so the runtime
 * drains effect completions on its own thread. */
static gboolean native_sdk_emit_wake_idle(gpointer data) {
    native_sdk_gtk_host_t *host = data;
    if (host && !host->did_shutdown) {
        native_sdk_emit(host, (native_sdk_gtk_event_t){ .kind = NATIVE_SDK_GTK_EVENT_WAKE });
    }
    return G_SOURCE_REMOVE;
}

void native_sdk_gtk_wake(native_sdk_gtk_host_t *host) {
    if (!host) return;
    /* g_idle_add is documented thread-safe: any thread may schedule onto
     * the default main context. */
    g_idle_add(native_sdk_emit_wake_idle, host);
}

/* Runs on the GLib main loop: emit one FRAME event there, so a
 * cross-thread frame request turns into an ordinary frame turn. */
static gboolean native_sdk_emit_frame_idle(gpointer data) {
    native_sdk_gtk_host_t *host = data;
    if (host && !host->did_shutdown) {
        native_sdk_emit(host, (native_sdk_gtk_event_t){ .kind = NATIVE_SDK_GTK_EVENT_FRAME });
    }
    return G_SOURCE_REMOVE;
}

void native_sdk_gtk_request_frame(native_sdk_gtk_host_t *host) {
    if (!host) return;
    /* The automation arrival watcher's wake. Today the GTK host also
     * pumps FRAME continuously from frame_timer, so this only advances a
     * command by up to one tick — but the watcher must not DEPEND on
     * that pump: when frame emission becomes demand-driven this stays
     * the liveness guarantee for commands landing while the app idles. */
    g_idle_add(native_sdk_emit_frame_idle, host);
}

/* Platform image decoder: gdk-pixbuf handles PNG, JPEG, and every other
 * codec its loaders ship — the framework bundles none. Decoded rows are
 * repacked tightly (gdk-pixbuf rowstride may pad) as straight-alpha RGBA8,
 * the layout the canvas image pipeline expects. */
typedef struct {
    size_t max_pixels;
} native_sdk_image_fit_t;

#define NATIVE_SDK_MAX_DECODED_IMAGE_DIMENSION 8192

static void native_sdk_gtk_image_size_prepared(GdkPixbufLoader *loader, int width, int height, gpointer user_data) {
    native_sdk_image_fit_t *fit = user_data;
    if (!fit || fit->max_pixels == 0 || width <= 0 || height <= 0) return;
    double source_pixels = (double)width * (double)height;
    if (source_pixels <= (double)fit->max_pixels && width <= NATIVE_SDK_MAX_DECODED_IMAGE_DIMENSION && height <= NATIVE_SDK_MAX_DECODED_IMAGE_DIMENSION) return;
    double area_scale = sqrt((double)fit->max_pixels / source_pixels);
    double axis_scale = (double)NATIVE_SDK_MAX_DECODED_IMAGE_DIMENSION / (double)MAX(width, height);
    double scale = MIN(1.0, MIN(area_scale, axis_scale));
    int fitted_width = MAX(1, (int)floor((double)width * scale));
    int fitted_height = MAX(1, (int)floor((double)height * scale));
    /* Shrink the longer side, both on a tie: the fit treats the two axes
     * alike, so fitting a transposed size transposes the result. That is
     * what makes this callback right for quarter-turn EXIF orientations:
     * it sees the STORED size (the JPEG loader publishes the orientation
     * only after it), yet the upright pixels come out at exactly the fit
     * of the upright size, the size Windows and Apple hosts fit. */
    while ((size_t)fitted_width * (size_t)fitted_height > fit->max_pixels) {
        if (fitted_width > fitted_height) fitted_width -= 1;
        else if (fitted_height > fitted_width) fitted_height -= 1;
        else {
            fitted_width -= 1;
            fitted_height -= 1;
        }
    }
    gdk_pixbuf_loader_set_size(loader, fitted_width, fitted_height);
}

int native_sdk_gtk_decode_image(const uint8_t *bytes, size_t bytes_len, uint8_t *pixels, size_t pixels_len, size_t max_pixels, size_t *out_width, size_t *out_height) {
    if (out_width) *out_width = 0;
    if (out_height) *out_height = 0;
    if (!bytes || bytes_len == 0 || !pixels || max_pixels == 0) return 0;

    GdkPixbufLoader *loader = gdk_pixbuf_loader_new();
    if (!loader) return 0;
    native_sdk_image_fit_t fit = { .max_pixels = max_pixels };
    g_signal_connect(loader, "size-prepared", G_CALLBACK(native_sdk_gtk_image_size_prepared), &fit);
    gboolean ok = gdk_pixbuf_loader_write(loader, bytes, bytes_len, NULL);
    ok = gdk_pixbuf_loader_close(loader, NULL) && ok;
    GdkPixbuf *decoded = ok ? gdk_pixbuf_loader_get_pixbuf(loader) : NULL;
    if (!decoded) {
        g_object_unref(loader);
        return 0;
    }

    /* Turn the stored pixels upright, as ImageIO's transformed thumbnail
     * does on Apple platforms: loaders hand out the stored layout and
     * record the EXIF orientation as the "orientation" option, which
     * GdkPixbufLoader copies onto the pixbuf it rescales to the size the
     * fit above requests (codecs such as JPEG reach only some sizes).
     * Returns a new pixbuf, or another reference to `decoded` when there
     * is nothing to turn. */
    GdkPixbuf *upright = gdk_pixbuf_apply_embedded_orientation(decoded);
    if (!upright) {
        g_object_unref(loader);
        return 0;
    }

    /* Normalize to 8-bit RGBA (palette/grayscale decode as RGB(A)); the
     * added alpha channel is opaque, gdk-pixbuf alpha is already straight. */
    GdkPixbuf *rgba = gdk_pixbuf_get_has_alpha(upright)
        ? g_object_ref(upright)
        : gdk_pixbuf_add_alpha(upright, FALSE, 0, 0, 0);
    g_object_unref(upright);
    if (!rgba || gdk_pixbuf_get_bits_per_sample(rgba) != 8 || gdk_pixbuf_get_n_channels(rgba) != 4) {
        if (rgba) g_object_unref(rgba);
        g_object_unref(loader);
        return 0;
    }

    int width_px = gdk_pixbuf_get_width(rgba);
    int height_px = gdk_pixbuf_get_height(rgba);
    if (width_px <= 0 || height_px <= 0 || width_px > NATIVE_SDK_MAX_DECODED_IMAGE_DIMENSION || height_px > NATIVE_SDK_MAX_DECODED_IMAGE_DIMENSION) {
        g_object_unref(rgba);
        g_object_unref(loader);
        return 0;
    }
    size_t width = (size_t)width_px;
    size_t height = (size_t)height_px;
    if (out_width) *out_width = width;
    if (out_height) *out_height = height;
    size_t byte_len = width * height * 4;
    if (pixels_len < byte_len) {
        g_object_unref(rgba);
        g_object_unref(loader);
        return -1;
    }

    const guchar *source = gdk_pixbuf_read_pixels(rgba);
    size_t rowstride = (size_t)gdk_pixbuf_get_rowstride(rgba);
    for (size_t row = 0; row < height; row += 1) {
        memcpy(pixels + row * width * 4, source + row * rowstride, width * 4);
    }
    g_object_unref(rgba);
    g_object_unref(loader);
    return 1;
}

void native_sdk_gtk_load_webview(native_sdk_gtk_host_t *host, const char *source, size_t source_len, int source_kind, const char *asset_root, size_t asset_root_len, const char *asset_entry, size_t asset_entry_len, const char *asset_origin, size_t asset_origin_len, int spa_fallback) {
    native_sdk_gtk_load_window_webview(host, 1, source, source_len, source_kind, asset_root, asset_root_len, asset_entry, asset_entry_len, asset_origin, asset_origin_len, spa_fallback);
}

void native_sdk_gtk_load_window_webview(native_sdk_gtk_host_t *host, uint64_t window_id, const char *source, size_t source_len, int source_kind, const char *asset_root, size_t asset_root_len, const char *asset_entry, size_t asset_entry_len, const char *asset_origin, size_t asset_origin_len, int spa_fallback) {
#if !NATIVE_SDK_HAS_WEBKITGTK
    /* Web layer compiled out: the runtime's web-layer gate answers every
     * webview path with error.WebViewLayerNotBuilt before it can reach
     * the host, so this stub (like the Windows host's) is belt-and-braces
     * for a caller that bypassed the gate — a quiet no-op, never a
     * half-started WebKit stack. */
    (void)host;
    (void)window_id;
    (void)source;
    (void)source_len;
    (void)source_kind;
    (void)asset_root;
    (void)asset_root_len;
    (void)asset_entry;
    (void)asset_entry_len;
    (void)asset_origin;
    (void)asset_origin_len;
    (void)spa_fallback;
#else
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    /* Loading a source is what materializes the window's lazy main
     * WebView; the runtime never issues a load for a canvas-first app
     * with the default empty source (sceneNeedsMainWebView), so a window
     * that never reaches here never starts WebKit. */
    if (!win) return;
    if (!win->web_view && win->stack_root && !native_sdk_web_sandbox_ready(host, win->gtk_window, 1)) {
        native_sdk_clear_blocked_load(win);
        win->has_blocked_load = 1;
        win->blocked_source = native_sdk_strndup(source ? source : "", source ? source_len : 0);
        win->blocked_source_len = source ? source_len : 0;
        win->blocked_source_kind = source_kind;
        win->blocked_asset_root = native_sdk_strndup(asset_root ? asset_root : "", asset_root ? asset_root_len : 0);
        win->blocked_asset_entry = native_sdk_strndup(asset_entry ? asset_entry : "", asset_entry ? asset_entry_len : 0);
        win->blocked_asset_origin = native_sdk_strndup(asset_origin ? asset_origin : "", asset_origin ? asset_origin_len : 0);
        win->blocked_spa_fallback = spa_fallback;
        native_sdk_report_sandbox_launch_failed(host, win->id);
        return;
    }
    if (!native_sdk_ensure_main_webview(win)) return;
    native_sdk_clear_blocked_load(win);

    char *src = native_sdk_strndup(source, source_len);
    if (!src) return;

    native_sdk_clear_window_source(win);
    if (source_kind == 1) {
        webkit_web_view_load_uri(win->web_view, src);
    } else if (source_kind == 2) {
        char *root = asset_root_len > 0 ? native_sdk_strndup(asset_root, asset_root_len) : native_sdk_strndup(".", 1);
        char *entry = asset_entry_len > 0 ? native_sdk_strndup(asset_entry, asset_entry_len) : native_sdk_strndup("index.html", strlen("index.html"));
        char *public_origin = asset_origin_len > 0 ? native_sdk_strndup(asset_origin, asset_origin_len) : native_sdk_strndup("zero://app", strlen("zero://app"));
        int needs_private_origin = public_origin && !native_sdk_request_web_view_supported() && native_sdk_window_uses_public_asset_origin(host, win, public_origin);
        char *origin = needs_private_origin ? native_sdk_internal_asset_origin(window_id) : (public_origin ? native_sdk_strndup(public_origin, strlen(public_origin)) : NULL);
        if (!root || !entry || !public_origin || !origin) {
            free(root);
            free(entry);
            free(origin);
            free(public_origin);
            free(src);
            return;
        }
        while (entry[0] == '/') memmove(entry, entry + 1, strlen(entry));
        if (!native_sdk_path_is_safe(entry)) {
            free(entry);
            entry = native_sdk_strndup("index.html", strlen("index.html"));
            if (!entry) {
                free(root);
                free(origin);
                free(public_origin);
                free(src);
                return;
            }
        }
        char *root_path = native_sdk_asset_root_path(root);
        char *canonical_root = g_canonicalize_filename(root_path, NULL);
        g_free(root_path);
        free(root);
        win->asset_root = canonical_root ? native_sdk_strndup(canonical_root, strlen(canonical_root)) : native_sdk_strndup(".", 1);
        g_free(canonical_root);
        win->asset_entry = entry;
        win->asset_origin = origin;
        win->bridge_origin = public_origin;
        win->spa_fallback = spa_fallback != 0;

        char *uri = g_strdup_printf("%s/%s", origin, entry);
        webkit_web_view_load_uri(win->web_view, uri);
        g_free(uri);
    } else {
        win->bridge_origin = native_sdk_strndup("zero://inline", strlen("zero://inline"));
        webkit_web_view_load_html(win->web_view, src, "zero://inline");
    }
    win->main_source = src;
    win->main_source_kind = source_kind;
#endif
}

void native_sdk_gtk_set_bridge_callback(native_sdk_gtk_host_t *host, native_sdk_gtk_bridge_callback_t callback, void *context) {
    host->bridge_callback = callback;
    host->bridge_context = context;
}

void native_sdk_gtk_set_activation_token_source(native_sdk_gtk_host_t *host, native_sdk_gtk_take_activation_token_t take) {
    if (host) host->take_activation_token = take;
}

void native_sdk_gtk_bridge_respond(native_sdk_gtk_host_t *host, const char *response, size_t response_len) {
    native_sdk_gtk_bridge_respond_window(host, 1, response, response_len);
}

void native_sdk_gtk_bridge_respond_window(native_sdk_gtk_host_t *host, uint64_t window_id, const char *response, size_t response_len) {
    native_sdk_gtk_bridge_respond_webview(host, window_id, "main", 4, response, response_len);
}

void native_sdk_gtk_bridge_respond_webview(native_sdk_gtk_host_t *host, uint64_t window_id, const char *webview_label, size_t webview_label_len, const char *response, size_t response_len) {
#if !NATIVE_SDK_HAS_WEBKITGTK
    /* No web layer, no page that could have sent the request. */
    (void)host;
    (void)window_id;
    (void)webview_label;
    (void)webview_label_len;
    (void)response;
    (void)response_len;
#else
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    if (!win) return;
    char *label = webview_label_len > 0 ? native_sdk_strndup(webview_label, webview_label_len) : native_sdk_strndup("main", 4);
    if (!label) return;
    WebKitWebView *target = NULL;
    if (strcmp(label, "main") == 0) {
        /* Peek, never ensure: a completion can only answer a request a
         * live page sent, so a still-lazy main WebView has nothing to
         * deliver to (and a child webview's response must not be dropped
         * just because the window's main WebView never materialized). */
        target = win->web_view;
    } else {
        native_sdk_gtk_webview_t *webview = native_sdk_find_webview(win, label);
        if (webview) target = webview->web_view;
    }
    free(label);
    if (!target) return;

    char *resp = native_sdk_strndup(response, response_len);
    if (!resp) return;

    size_t prefix_len = strlen("window.zero&&window.zero._complete(");
    size_t suffix_len = 2; /* ); */
    size_t script_len = prefix_len + response_len + suffix_len;
    char *script = malloc(script_len + 1);
    if (script) {
        memcpy(script, "window.zero&&window.zero._complete(", prefix_len);
        memcpy(script + prefix_len, resp, response_len);
        memcpy(script + prefix_len + response_len, ");", suffix_len);
        script[script_len] = '\0';
        webkit_web_view_evaluate_javascript(target, script, -1, NULL, NULL, NULL, NULL, NULL);
        free(script);
    }
    free(resp);
#endif
}

void native_sdk_gtk_emit_window_event(native_sdk_gtk_host_t *host, uint64_t window_id, const char *name, size_t name_len, const char *detail_json, size_t detail_json_len) {
#if !NATIVE_SDK_HAS_WEBKITGTK
    /* No web layer, no page with listeners to miss. */
    (void)host;
    (void)window_id;
    (void)name;
    (void)name_len;
    (void)detail_json;
    (void)detail_json_len;
#else
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    /* Peek, never ensure: a still-lazy main WebView has no page and so
     * no listeners to miss. */
    if (!win || !win->web_view) return;
    char *event_name = native_sdk_strndup(name, name_len);
    char *detail = native_sdk_strndup(detail_json, detail_json_len);
    if (!event_name || !detail) {
        free(event_name);
        free(detail);
        return;
    }
    GString *script = g_string_new("window.zero&&window.zero._emit(");
    g_string_append_c(script, '"');
    for (const char *p = event_name; *p; p++) {
        if (*p == '"' || *p == '\\') g_string_append_c(script, '\\');
        g_string_append_c(script, *p);
    }
    g_string_append(script, "\",");
    g_string_append(script, detail[0] ? detail : "null");
    g_string_append(script, ");");
    webkit_web_view_evaluate_javascript(win->web_view, script->str, -1, NULL, NULL, NULL, NULL, NULL);
    g_string_free(script, TRUE);
    free(event_name);
    free(detail);
#endif
}

void native_sdk_gtk_set_webview_security(native_sdk_gtk_host_t *host, const native_sdk_webview_policy_t *views, size_t count) {
    host->webview_policies = (native_sdk_webview_policies_t){ views, count };
}

void native_sdk_gtk_set_security_policy(native_sdk_gtk_host_t *host, const char *allowed_origins, size_t allowed_origins_len, const char *external_urls, size_t external_urls_len, int external_action) {
    native_sdk_free_string_list(host->allowed_origins, host->allowed_origins_count);
    native_sdk_free_string_list(host->allowed_external_urls, host->allowed_external_urls_count);
    host->allowed_origins = native_sdk_parse_newline_list(allowed_origins, allowed_origins_len, &host->allowed_origins_count);
    host->allowed_external_urls = native_sdk_parse_newline_list(external_urls, external_urls_len, &host->allowed_external_urls_count);
    host->external_link_action = external_action;
}

void native_sdk_gtk_set_menus(native_sdk_gtk_host_t *host, const char *const *menu_titles, const size_t *menu_title_lens, size_t menu_count, const uint32_t *item_menu_indices, const char *const *item_labels, const size_t *item_label_lens, const char *const *item_commands, const size_t *item_command_lens, const char *const *item_keys, const size_t *item_key_lens, const uint32_t *item_modifiers, const int *item_separators, const int *item_enabled, const int *item_checked, size_t item_count) {
    if (!host) return;
    native_sdk_clear_menu_actions(host);
    if (host->menu_model) {
        g_object_unref(host->menu_model);
        host->menu_model = NULL;
    }

    if (menu_count == 0) {
        for (int i = 0; i < host->window_count; i++) native_sdk_apply_menu_model_to_window(host, &host->windows[i]);
        return;
    }
    if (!menu_titles || !menu_title_lens) return;
    if (item_count > 0 && (!item_menu_indices || !item_labels || !item_label_lens || !item_commands || !item_command_lens || !item_keys || !item_key_lens || !item_modifiers || !item_separators || !item_enabled || !item_checked)) return;

    GMenu *menubar = g_menu_new();
    for (size_t menu_index = 0; menu_index < menu_count; menu_index++) {
        char *title = native_sdk_strndup(menu_titles[menu_index], menu_title_lens[menu_index]);
        if (!title) continue;
        GMenu *menu = g_menu_new();
        GMenu *section = g_menu_new();

        for (size_t item_index = 0; item_index < item_count; item_index++) {
            if (item_menu_indices[item_index] != menu_index) continue;
            if (item_separators[item_index]) {
                native_sdk_append_menu_section(menu, &section);
                continue;
            }
            if (host->menu_action_count >= NATIVE_SDK_MAX_MENU_ITEMS) continue;

            char *label = native_sdk_strndup(item_labels[item_index], item_label_lens[item_index]);
            char *command = native_sdk_strndup(item_commands[item_index], item_command_lens[item_index]);
            char *key = native_sdk_strndup(item_keys[item_index], item_key_lens[item_index]);
            if (!label || !command || !key) {
                free(label);
                free(command);
                free(key);
                continue;
            }
            /* Canonicalize to lowercase, the shortcut-storage rule: key
             * names validate case-insensitively, and the accelerator
             * translation below matches the canonical spellings. */
            for (char *p = key; *p; p++) {
                if (*p >= 'A' && *p <= 'Z') *p = (char)(*p - 'A' + 'a');
            }

            native_sdk_gtk_menu_action_t *menu_action = &host->menu_actions[host->menu_action_count];
            memset(menu_action, 0, sizeof(*menu_action));
            menu_action->name = g_strdup_printf("zn-menu-%d", host->menu_action_count + 1);
            menu_action->command = command;
            menu_action->host = host;
            if (!menu_action->name || !menu_action->command) {
                g_free(menu_action->name);
                free(menu_action->command);
                memset(menu_action, 0, sizeof(*menu_action));
                free(label);
                free(key);
                continue;
            }

            GSimpleAction *action = item_checked[item_index]
                ? g_simple_action_new_stateful(menu_action->name, NULL, g_variant_new_boolean(TRUE))
                : g_simple_action_new(menu_action->name, NULL);
            g_simple_action_set_enabled(action, item_enabled[item_index] != 0);
            g_signal_connect(action, "activate", G_CALLBACK(native_sdk_menu_action_activate), menu_action);
            g_action_map_add_action(G_ACTION_MAP(host->app), G_ACTION(action));
            g_object_unref(action);

            char *detailed = g_strdup_printf("app.%s", menu_action->name);
            GMenuItem *gitem = g_menu_item_new(label, detailed);
            if (item_checked[item_index]) g_menu_item_set_attribute(gitem, "toggle-type", "s", "check");
            g_menu_append_item(section, gitem);
            g_object_unref(gitem);

            char *accel = native_sdk_menu_accel(key, item_modifiers[item_index]);
            if (accel && accel[0]) {
                const char *accels[] = { accel, NULL };
                gtk_application_set_accels_for_action(host->app, detailed, accels);
            }
            g_free(detailed);
            g_free(accel);
            free(label);
            free(key);
            host->menu_action_count++;
        }

        native_sdk_append_menu_section(menu, &section);
        g_object_unref(section);
        g_menu_append_submenu(menubar, title, G_MENU_MODEL(menu));
        g_object_unref(menu);
        free(title);
    }

    host->menu_model = G_MENU_MODEL(menubar);
    for (int i = 0; i < host->window_count; i++) native_sdk_apply_menu_model_to_window(host, &host->windows[i]);
}

void native_sdk_gtk_set_shortcuts(native_sdk_gtk_host_t *host, const char *const *ids, const size_t *id_lens, const char *const *keys, const size_t *key_lens, const uint32_t *modifiers, size_t count) {
    if (!host) return;
    native_sdk_clear_shortcuts(host);
    if (!ids || !id_lens || !keys || !key_lens || !modifiers) return;
    size_t limit = count < NATIVE_SDK_MAX_SHORTCUTS ? count : NATIVE_SDK_MAX_SHORTCUTS;
    for (size_t i = 0; i < limit; i++) {
        if (!ids[i] || !keys[i] || id_lens[i] == 0 || key_lens[i] == 0) continue;
        native_sdk_gtk_shortcut_t *shortcut = &host->shortcuts[host->shortcut_count];
        shortcut->id = native_sdk_strndup(ids[i], id_lens[i]);
        shortcut->key = native_sdk_strndup(keys[i], key_lens[i]);
        shortcut->modifiers = modifiers[i];
        if (!shortcut->id || !shortcut->key) {
            free(shortcut->id);
            free(shortcut->key);
            memset(shortcut, 0, sizeof(*shortcut));
            continue;
        }
        for (char *p = shortcut->key; *p; p++) {
            if (*p >= 'A' && *p <= 'Z') *p = (char)(*p - 'A' + 'a');
        }
        host->shortcut_count++;
    }
}

int native_sdk_gtk_create_window(native_sdk_gtk_host_t *host, uint64_t window_id, const char *window_title, size_t window_title_len, const char *window_label, size_t window_label_len, double x, double y, double width, double height, int restore_frame, int initial_placement, int restore_policy, int resizable, int titlebar_style, double min_width, double min_height, int show_policy, uint32_t window_flags) {
    char *title = window_title_len > 0 ? native_sdk_strndup(window_title, window_title_len) : NULL;
    char *label = window_label_len > 0 ? native_sdk_strndup(window_label, window_label_len) : NULL;
    native_sdk_gtk_window_t *win = native_sdk_create_window_internal(host, window_id, title, label, x, y, width, height, restore_frame, initial_placement, restore_policy, resizable, titlebar_style, min_width, min_height, show_policy, window_flags);
    free(title);
    free(label);
    if (!win) return 0;

    if (!win->show_on_first_present && !win->policy_hidden) native_sdk_show_window_implicit(win);
    return 1;
}

static gboolean native_sdk_app_timer_tick(gpointer data) {
    native_sdk_gtk_app_timer_t *slot = data;
    if (!slot || !slot->in_use || !slot->host) return G_SOURCE_REMOVE;
    const uint64_t timer_id = slot->id;
    const int repeats = slot->repeats;
    /* A non-repeating timer frees its slot BEFORE emitting so the
     * handler may re-arm the same id (same contract as the AppKit
     * host's app timers). */
    if (!repeats) {
        slot->in_use = 0;
        slot->source = 0;
    }
    native_sdk_emit(slot->host, (native_sdk_gtk_event_t){
        .kind = NATIVE_SDK_GTK_EVENT_TIMER,
        .timer_id = timer_id,
        .timestamp_ns = native_sdk_gpu_timestamp_ns(),
    });
    return repeats ? G_SOURCE_CONTINUE : G_SOURCE_REMOVE;
}

void native_sdk_gtk_start_timer(native_sdk_gtk_host_t *host, uint64_t timer_id, uint64_t interval_ns, int repeats) {
    if (!host) return;
    native_sdk_gtk_cancel_timer(host, timer_id);
    native_sdk_gtk_app_timer_t *slot = NULL;
    for (int i = 0; i < NATIVE_SDK_MAX_TIMERS; i++) {
        if (!host->timers[i].in_use) {
            slot = &host->timers[i];
            break;
        }
    }
    if (!slot) return;
    guint interval_ms = (guint)(interval_ns / 1000000u);
    if (interval_ms == 0) interval_ms = 1;
    slot->id = timer_id;
    slot->repeats = repeats;
    slot->host = host;
    slot->in_use = 1;
    slot->source = g_timeout_add(interval_ms, native_sdk_app_timer_tick, slot);
}

void native_sdk_gtk_cancel_timer(native_sdk_gtk_host_t *host, uint64_t timer_id) {
    if (!host) return;
    for (int i = 0; i < NATIVE_SDK_MAX_TIMERS; i++) {
        if (host->timers[i].in_use && host->timers[i].id == timer_id) {
            if (host->timers[i].source) g_source_remove(host->timers[i].source);
            host->timers[i].in_use = 0;
            host->timers[i].source = 0;
        }
    }
}

int native_sdk_gtk_start_window_drag(native_sdk_gtk_host_t *host, uint64_t window_id) {
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    if (!win || !win->gtk_window) return 0;
    /* No recorded press (synthetic automation input, or a drag request
     * outside any pointer gesture): succeed as a no-op — only an unknown
     * window is an error, matching the AppKit host. */
    native_sdk_window_begin_interactive_move(win);
    return 1;
}

int native_sdk_gtk_set_window_drag_regions(native_sdk_gtk_host_t *host, uint64_t window_id, const char *label, size_t label_len, const double *rects, const int *exclusions, size_t count) {
    if (!host || !label || label_len == 0) return 0;
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    if (!win) return 0;
    char *label_copy = native_sdk_strndup(label, label_len);
    if (!label_copy) return 0;
    native_sdk_gtk_native_view_t *view = native_sdk_find_native_view(win, label_copy);
    free(label_copy);
    if (!view || view->kind != NATIVE_SDK_GTK_VIEW_GPU_SURFACE) return 0;
    free(view->drag_regions);
    view->drag_regions = NULL;
    view->drag_region_count = 0;
    if (count == 0) return 1;
    view->drag_regions = malloc(count * sizeof(*view->drag_regions));
    if (!view->drag_regions) return 0;
    for (size_t i = 0; i < count; i++) {
        view->drag_regions[i].x = rects[i * 4 + 0];
        view->drag_regions[i].y = rects[i * 4 + 1];
        view->drag_regions[i].width = rects[i * 4 + 2];
        view->drag_regions[i].height = rects[i * 4 + 3];
        view->drag_regions[i].exclusion = exclusions[i];
    }
    view->drag_region_count = count;
    return 1;
}

/* Chrome geometry for hidden-titlebar (client-side decorated) windows.
 * Everything is live widget geometry, never a hardcoded pixel count:
 * the band height is the header bar's allocation (its natural measure
 * before the first layout pass), and the control insets come from the
 * two GtkWindowControls clusters, so a theme change or a user flipping
 * gtk-decoration-layout is reflected on the next query. Side is decided
 * by MEASURED position, not by pack end — right-to-left locales mirror
 * the packing, and the inset is a visual-edge fact. The inset formula
 * mirrors the AppKit host: the cluster's far edge plus the margin the
 * bar leaves before it, so padded content stays visually symmetric.
 * The buttons frame is reported in the BAND's coordinates (top-left
 * origin at the band's top-left): on this toolkit the band sits above
 * the canvas rather than overlaying it, so the band, not the content,
 * is the frame the cluster lives in. Fullscreen hides the titlebar and
 * honestly reports zero; .standard windows report zero always. */
int native_sdk_gtk_window_chrome(native_sdk_gtk_host_t *host, uint64_t window_id, double *top, double *left, double *bottom, double *right, double *buttons_x, double *buttons_y, double *buttons_width, double *buttons_height) {
    *top = 0;
    *left = 0;
    *bottom = 0;
    *right = 0;
    *buttons_x = 0;
    *buttons_y = 0;
    *buttons_width = 0;
    *buttons_height = 0;
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    if (!win || !win->gtk_window) return 0;
    if (!win->header_bar) return 1;
    if (gtk_window_is_fullscreen(win->gtk_window)) return 1;
    int bar_height = gtk_widget_get_height(win->header_bar);
    const int bar_width = gtk_widget_get_width(win->header_bar);
    if (bar_height <= 0) {
        int minimum = 0;
        int natural = 0;
        gtk_widget_measure(win->header_bar, GTK_ORIENTATION_VERTICAL, -1, &minimum, &natural, NULL, NULL);
        bar_height = natural > minimum ? natural : minimum;
    }
    if (bar_height <= 0) return 1;
    *top = (double)bar_height;
    /* Pre-first-allocation there is no measured control geometry yet;
     * the runtime re-queries chrome on every canvas resize, and the
     * first real layout pass delivers the clusters. */
    if (bar_width <= 0) return 1;
    GtkWidget *clusters[2] = { win->window_controls_start, win->window_controls_end };
    graphene_rect_t united;
    int have_cluster = 0;
    for (int i = 0; i < 2; i++) {
        GtkWidget *controls = clusters[i];
        if (!controls || gtk_window_controls_get_empty(GTK_WINDOW_CONTROLS(controls))) continue;
        graphene_rect_t bounds;
        if (!gtk_widget_compute_bounds(controls, win->header_bar, &bounds)) continue;
        if (bounds.size.width <= 0 || bounds.size.height <= 0) continue;
        const double min_x = bounds.origin.x;
        const double max_x = bounds.origin.x + bounds.size.width;
        if ((min_x + max_x) / 2 < (double)bar_width / 2) {
            const double inset = max_x + min_x;
            if (inset > *left) *left = inset;
        } else {
            const double inset = ((double)bar_width - min_x) + ((double)bar_width - max_x);
            if (inset > *right) *right = inset;
        }
        if (have_cluster) {
            graphene_rect_union(&united, &bounds, &united);
        } else {
            united = bounds;
            have_cluster = 1;
        }
    }
    if (have_cluster) {
        *buttons_x = united.origin.x;
        *buttons_y = united.origin.y;
        *buttons_width = united.size.width;
        *buttons_height = united.size.height;
    }
    return 1;
}

/* window_placement_fn: the placement cache (native_sdk_gtk_placement_t),
 * which keeps answering after the window closes. */
int native_sdk_gtk_window_placement(native_sdk_gtk_host_t *host, uint64_t window_id, double *x, double *y, double *width, double *height, int *maximized) {
    if (!host) return 0;
    const native_sdk_gtk_placement_t *placement = native_sdk_find_placement(host, window_id);
    if (!placement) return 0;
    *x = placement->x;
    *y = placement->y;
    *width = placement->width;
    *height = placement->height;
    *maximized = placement->maximized;
    return 1;
}

int native_sdk_gtk_focus_window(native_sdk_gtk_host_t *host, uint64_t window_id) {
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    if (!win || !win->gtk_window) return 0;
    native_sdk_cancel_deferred_show(win);
    win->policy_hidden = 0;
    native_sdk_apply_activation_token(win);
    gtk_window_present(win->gtk_window);
    win->shown = 1;
    win->shown_once = 1;
    native_sdk_emit_window_frame(host, win, 1);
    return 1;
}

int native_sdk_gtk_show_window(native_sdk_gtk_host_t *host, uint64_t window_id) {
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    if (!win || !win->gtk_window) return 0;
    native_sdk_cancel_deferred_show(win);
    win->policy_hidden = 0;
    if (!win->activate_on_show) gtk_window_unminimize(win->gtk_window);
    if (win->activate_on_show) native_sdk_apply_activation_token(win);
    native_sdk_show_window_implicit(win);
    native_sdk_emit_window_frame(host, win, 1);
    return 1;
}

int native_sdk_gtk_hide_window(native_sdk_gtk_host_t *host, uint64_t window_id) {
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    if (!win || !win->gtk_window) return 0;
    native_sdk_cancel_deferred_show(win);
    win->policy_hidden = 1;
    win->shown = 0;
    gtk_widget_set_visible(GTK_WIDGET(win->gtk_window), FALSE);
    native_sdk_emit_window_frame(host, win, 1);
    return 1;
}

int native_sdk_gtk_close_window(native_sdk_gtk_host_t *host, uint64_t window_id) {
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    if (!win || !win->gtk_window) return 0;
    gtk_window_close(win->gtk_window);
    return 1;
}

/* The real OS minimize verb, for app-drawn window controls (a chromeless
 * window has no themed button cluster): the same call the drag channel's
 * double-click convention already uses. */
int native_sdk_gtk_minimize_window(native_sdk_gtk_host_t *host, uint64_t window_id) {
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    if (!win || !win->gtk_window) return 0;
    gtk_window_minimize(win->gtk_window);
    return 1;
}

/* The caption verbs a page- or app-drawn title bar needs, with the
 * Windows host's answers: 1 done (or already in that state), 0 no such
 * window, -1 not resizable (the system does not maximize it either),
 * -2 not on screen. The resulting state arrives the way a caption
 * double-click's does, through notify::maximized and its frame event. */
int native_sdk_gtk_maximize_window(native_sdk_gtk_host_t *host, uint64_t window_id) {
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    if (!win || !win->gtk_window) return 0;
    if (!gtk_window_get_resizable(win->gtk_window)) return -1;
    if (!gtk_widget_get_visible(GTK_WIDGET(win->gtk_window))) return -2;
    gtk_window_maximize(win->gtk_window);
    return 1;
}

int native_sdk_gtk_unmaximize_window(native_sdk_gtk_host_t *host, uint64_t window_id) {
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    if (!win || !win->gtk_window) return 0;
    if (!gtk_window_is_maximized(win->gtk_window)) return 1;
    if (!gtk_widget_get_visible(GTK_WIDGET(win->gtk_window))) return -2;
    gtk_window_unmaximize(win->gtk_window);
    return 1;
}

/* Close as the window manager's close button does: gtk_window_close
 * emits close-request, so the same on_close_request path runs. */
int native_sdk_gtk_request_close_window(native_sdk_gtk_host_t *host, uint64_t window_id) {
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    if (!win || !win->gtk_window) return 0;
    gtk_window_close(win->gtk_window);
    return 1;
}

int native_sdk_gtk_create_view(native_sdk_gtk_host_t *host, uint64_t window_id, const char *label, size_t label_len, int kind, const char *parent, size_t parent_len, double x, double y, double width, double height, int layer, int visible, int enabled, const char *role, size_t role_len, const char *accessibility_label, size_t accessibility_label_len, const char *text, size_t text_len, const char *command, size_t command_len) {
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    if (!win || !win->stack_root || label_len == 0 || !native_sdk_valid_native_view_frame(x, y, width, height)) return 0;
    if (!native_sdk_is_supported_native_view_kind(kind)) return 0;
    if (!native_sdk_valid_native_view_strings(label_len, parent_len, role_len, accessibility_label_len, text_len, command_len)) return 0;
    if (win->native_view_count >= NATIVE_SDK_MAX_NATIVE_VIEWS) return 0;

    char *label_copy = native_sdk_strndup(label, label_len);
    char *parent_copy = parent_len > 0 ? native_sdk_strndup(parent, parent_len) : NULL;
    char *role_copy = role_len > 0 ? native_sdk_strndup(role, role_len) : NULL;
    char *accessibility_label_copy = accessibility_label_len > 0 ? native_sdk_strndup(accessibility_label, accessibility_label_len) : NULL;
    char *text_copy = text_len > 0 ? native_sdk_strndup(text, text_len) : NULL;
    char *command_copy = command_len > 0 ? native_sdk_strndup(command, command_len) : NULL;
    if (!label_copy || (parent_len > 0 && !parent_copy) || (role_len > 0 && !role_copy) || (accessibility_label_len > 0 && !accessibility_label_copy) || (text_len > 0 && !text_copy) || (command_len > 0 && !command_copy)) {
        free(label_copy);
        free(parent_copy);
        free(role_copy);
        free(accessibility_label_copy);
        free(text_copy);
        free(command_copy);
        return 0;
    }
    if (native_sdk_find_native_view(win, label_copy)) {
        free(label_copy);
        free(parent_copy);
        free(role_copy);
        free(accessibility_label_copy);
        free(text_copy);
        free(command_copy);
        return 0;
    }

    GtkWidget *parent_widget = win->stack_root;
    if (parent_copy && parent_copy[0]) {
        native_sdk_gtk_native_view_t *parent_view = native_sdk_find_native_view(win, parent_copy);
        if (!parent_view || !parent_view->widget || !GTK_IS_FIXED(parent_view->widget)) {
            free(label_copy);
            free(parent_copy);
            free(role_copy);
            free(accessibility_label_copy);
            free(text_copy);
            free(command_copy);
            return 0;
        }
        parent_widget = parent_view->widget;
    }

    const char *display_text = text_copy && text_copy[0] ? text_copy : (role_copy && role_copy[0] ? role_copy : label_copy);
    GtkWidget *widget = native_sdk_make_native_widget(kind, label_copy, display_text);
    if (!widget) {
        free(label_copy);
        free(parent_copy);
        free(role_copy);
        free(accessibility_label_copy);
        free(text_copy);
        free(command_copy);
        return 0;
    }

    int slot = -1;
    for (int i = 0; i < NATIVE_SDK_MAX_NATIVE_VIEWS; i++) {
        if (!win->native_views[i].label) {
            slot = i;
            break;
        }
    }
    if (slot < 0) {
        g_object_ref_sink(widget);
        g_object_unref(widget);
        free(label_copy);
        free(parent_copy);
        free(role_copy);
        free(accessibility_label_copy);
        free(text_copy);
        free(command_copy);
        return 0;
    }

    native_sdk_gtk_native_view_t *view = &win->native_views[slot];
    memset(view, 0, sizeof(*view));
    view->label = label_copy;
    view->parent = parent_copy;
    view->role = role_copy;
    view->accessibility_label = accessibility_label_copy;
    view->text = text_copy;
    view->command = command_copy;
    view->widget = widget;
    view->window = win;
    view->x = x;
    view->y = y;
    view->width = width;
    view->height = height;
    view->kind = kind;
    view->layer = layer;
    view->visible = visible != 0;
    view->enabled = enabled != 0;
    view->explicit_text = text_len > 0;

    if (view->parent && view->parent[0]) {
        gtk_fixed_put(GTK_FIXED(parent_widget), widget, x, y);
    } else {
        gtk_overlay_add_overlay(GTK_OVERLAY(parent_widget), widget);
    }
    native_sdk_apply_native_view_frame(view);
    native_sdk_apply_native_view_state(view, 1, display_text);
    native_sdk_configure_native_view_action(view);
    if (kind == NATIVE_SDK_GTK_VIEW_GPU_SURFACE) native_sdk_setup_gpu_surface_view(view);
    win->native_view_count++;
    native_sdk_reorder_overlays(win);
    return 1;
}

/* --------------------------------------------------------------------
 * Native context menus (GtkPopoverMenu).
 *
 * GTK-only — deliberately OUTSIDE the WebKit fences, so the menu path
 * compiles identically in web and native-only (stub) builds.
 */

/* Emit the one CONTEXT_MENU_ACTION event this request may produce (the
 * macOS host's payload contract: widget_id echoes the token,
 * menu_item_id 0 means dismissed). */
static void native_sdk_context_menu_emit(native_sdk_gtk_context_menu_t *menu, uint32_t item_id) {
    if (!menu || menu->emitted) return;
    menu->emitted = 1;
    native_sdk_emit(menu->host, (native_sdk_gtk_event_t){
        .kind = NATIVE_SDK_GTK_EVENT_CONTEXT_MENU_ACTION,
        .window_id = menu->window_id,
        .view_label = menu->view_label ? menu->view_label : "",
        .view_label_len = menu->view_label ? strlen(menu->view_label) : 0,
        .widget_id = menu->token,
        .menu_item_id = item_id,
    });
}

/* Drop `menu` from the host's pending-teardown list if it is there.
 * Called only from native_sdk_context_menu_free, so a state is unlinked
 * on every exit path — the teardown idle running normally (it frees
 * as its last act), a supersession freeing a dead-popover state, or
 * destroy draining the list. */
static void native_sdk_context_menu_unlink_teardown(native_sdk_gtk_context_menu_t *menu) {
    if (!menu->host) return;
    native_sdk_gtk_context_menu_t **cursor = &menu->host->context_menu_teardowns;
    while (*cursor) {
        if (*cursor == menu) {
            *cursor = menu->next_teardown;
            break;
        }
        cursor = &(*cursor)->next_teardown;
    }
    menu->next_teardown = NULL;
}

/* Balanced teardown of one presented menu (NO event emission): remove
 * the per-invocation action group from the presenting widget, drop the
 * weak pointers, unparent the popover (the parent holds the only ref,
 * so unparent finalizes it), and free the state. This may run from a
 * STALE teardown idle after a re-click already installed a successor
 * menu, so it must only ever touch its own per-invocation state: the
 * group removal names this request's unique namespace, never the
 * successor's. (Only GTK needs this guard: popovers are asynchronous.
 * The Windows host's TrackPopupMenu blocks the message-loop thread and
 * emits inline from a moved-out request, and the macOS host's
 * presentation block captures its menu, target, and token as locals
 * while popUpMenuPositioningItem blocks the main queue — neither can
 * interleave a successor with a pending teardown.) */
static void native_sdk_context_menu_free(native_sdk_gtk_context_menu_t *menu) {
    if (!menu) return;
    if (menu->teardown_idle) {
        g_source_remove(menu->teardown_idle);
        menu->teardown_idle = 0;
    }
    native_sdk_context_menu_unlink_teardown(menu);
    if (menu->parent) {
        gtk_widget_insert_action_group(menu->parent, menu->group_name, NULL);
        g_object_remove_weak_pointer(G_OBJECT(menu->parent), (gpointer *)&menu->parent);
    }
    if (menu->popover) {
        g_object_remove_weak_pointer(G_OBJECT(menu->popover), (gpointer *)&menu->popover);
        gtk_widget_unparent(menu->popover);
    }
    if (menu->host && menu->host->context_menu == menu) menu->host->context_menu = NULL;
    free(menu->view_label);
    free(menu);
}

/* Runs one main-loop turn after the popover closed: a selection's
 * action activation (delivered around the close) has already landed by
 * now, so an un-emitted request is honestly a dismissal — the same
 * one-turn-later emission discipline the macOS host applies after its
 * tracking loop ends. */
static gboolean native_sdk_context_menu_teardown_idle(gpointer data) {
    native_sdk_gtk_context_menu_t *menu = data;
    menu->teardown_idle = 0;
    native_sdk_context_menu_emit(menu, 0);
    native_sdk_context_menu_free(menu);
    return G_SOURCE_REMOVE;
}

static void native_sdk_context_menu_closed(GtkPopover *popover, gpointer data) {
    (void)popover;
    native_sdk_gtk_context_menu_t *menu = data;
    if (!menu->teardown_idle) {
        /* The idle captures `menu` (and through it the host) raw, so
         * its receipt goes on the host's pending-teardown list the
         * moment it exists — `host->context_menu` alone cannot reach a
         * superseded state, and an idle outliving the host would fire
         * into freed memory. */
        menu->teardown_idle = g_idle_add(native_sdk_context_menu_teardown_idle, menu);
        menu->next_teardown = menu->host->context_menu_teardowns;
        menu->host->context_menu_teardowns = menu;
    }
}

static void native_sdk_context_menu_item_activate(GSimpleAction *action, GVariant *parameter, gpointer data) {
    (void)parameter;
    native_sdk_gtk_context_menu_t *menu = data;
    uint32_t item_id = (uint32_t)GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(action), "native-sdk-item-id"));
    native_sdk_context_menu_emit(menu, item_id);
}

int native_sdk_gtk_show_context_menu(native_sdk_gtk_host_t *host, uint64_t window_id, const char *label, size_t label_len, double x, double y, uint64_t token, const native_sdk_gtk_context_menu_item_t *items, size_t count) {
    if (!host || !items || count == 0) return 0;
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    if (!win) return 0;
    /* Present on the view that took the click when the label resolves —
     * gtk_popover_set_pointing_to takes the PARENT widget's logical
     * coordinates, which is exactly the space the gpu-surface input
     * path reported the click's x/y in (widget-local logical doubles,
     * no scale conversion on either leg). Fall back to the window's
     * view host, mirroring the macOS contentView fallback. */
    GtkWidget *parent = win->stack_root;
    char *label_copy = label_len > 0 ? native_sdk_strndup(label, label_len) : NULL;
    native_sdk_gtk_native_view_t *view = native_sdk_find_native_view(win, label_copy);
    if (view && view->widget) parent = view->widget;
    if (!parent) {
        free(label_copy);
        return 0;
    }

    /* A menu already up (re-click while open): dismiss it — its closed
     * handler schedules its own teardown and dismissal event. That
     * teardown runs a loop turn from now, AFTER this successor is
     * installed, and still emits the superseded request's one dismissal
     * (with the old request's token — the runtime's token gate resolves
     * or swallows it against ITS pending request, never the
     * successor's), while the per-invocation group namespace keeps its
     * cleanup off the successor's action group. A state whose popover
     * already died with its window (weak pointer nulled, "closed" never
     * delivered) has no handler coming: free it here. */
    if (host->context_menu) {
        if (host->context_menu->popover) {
            gtk_popover_popdown(GTK_POPOVER(host->context_menu->popover));
        } else {
            native_sdk_context_menu_free(host->context_menu);
        }
    }

    native_sdk_gtk_context_menu_t *menu_state = calloc(1, sizeof(*menu_state));
    if (!menu_state) {
        free(label_copy);
        return 0;
    }
    menu_state->host = host;
    menu_state->window_id = window_id;
    menu_state->view_label = label_copy;
    menu_state->token = token;
    snprintf(menu_state->group_name, sizeof(menu_state->group_name), "native-sdk-context-%llu", (unsigned long long)++host->context_menu_serial);
    menu_state->parent = parent;
    g_object_add_weak_pointer(G_OBJECT(parent), (gpointer *)&menu_state->parent);

    /* The declared items become a sectioned GMenu — separators split
     * sections, the GMenu convention — wired to a fresh action group
     * inserted on the presenting widget under this request's unique
     * namespace. Every builder ref is dropped as soon as the next owner
     * holds its own (the set_menus discipline). */
    GSimpleActionGroup *group = g_simple_action_group_new();
    GMenu *menu = g_menu_new();
    GMenu *section = g_menu_new();
    for (size_t i = 0; i < count; i++) {
        if (items[i].separator) {
            if (g_menu_model_get_n_items(G_MENU_MODEL(section)) > 0) {
                g_menu_append_section(menu, NULL, G_MENU_MODEL(section));
            }
            g_object_unref(section);
            section = g_menu_new();
            continue;
        }
        char action_name[32];
        snprintf(action_name, sizeof(action_name), "item-%u", items[i].item_id);
        GSimpleAction *action = g_simple_action_new(action_name, NULL);
        g_simple_action_set_enabled(action, items[i].enabled != 0);
        g_object_set_data(G_OBJECT(action), "native-sdk-item-id", GUINT_TO_POINTER(items[i].item_id));
        g_signal_connect(action, "activate", G_CALLBACK(native_sdk_context_menu_item_activate), menu_state);
        g_action_map_add_action(G_ACTION_MAP(group), G_ACTION(action));
        g_object_unref(action); /* the group holds its own ref */
        char *item_label = native_sdk_strndup(items[i].label ? items[i].label : "", items[i].label_len);
        char detailed[80];
        snprintf(detailed, sizeof(detailed), "%s.item-%u", menu_state->group_name, items[i].item_id);
        GMenuItem *gitem = g_menu_item_new(item_label ? item_label : "", detailed);
        g_menu_append_item(section, gitem);
        g_object_unref(gitem); /* the section holds its own ref */
        free(item_label);
    }
    if (g_menu_model_get_n_items(G_MENU_MODEL(section)) > 0) {
        g_menu_append_section(menu, NULL, G_MENU_MODEL(section));
    }
    g_object_unref(section);

    gtk_widget_insert_action_group(parent, menu_state->group_name, G_ACTION_GROUP(group));
    g_object_unref(group); /* the widget holds its own ref */

    GtkWidget *popover = gtk_popover_menu_new_from_model(G_MENU_MODEL(menu));
    g_object_unref(menu); /* the popover holds its own model ref */
    gtk_widget_set_parent(popover, parent); /* sinks the floating ref; the parent owns it */
    gtk_popover_set_has_arrow(GTK_POPOVER(popover), FALSE);
    GdkRectangle pointing_to = { (int)x, (int)y, 1, 1 };
    gtk_popover_set_pointing_to(GTK_POPOVER(popover), &pointing_to);
    menu_state->popover = popover;
    g_object_add_weak_pointer(G_OBJECT(popover), (gpointer *)&menu_state->popover);
    g_signal_connect(popover, "closed", G_CALLBACK(native_sdk_context_menu_closed), menu_state);
    host->context_menu = menu_state;
    /* Popovers are asynchronous (no nested tracking loop): popup returns
     * immediately and the selection arrives through the action group,
     * so presenting synchronously from the requesting dispatch is safe —
     * the macOS host defers a turn only because NSMenu's popUp blocks. */
    gtk_popover_popup(GTK_POPOVER(popover));
    return 1;
}

int native_sdk_gtk_request_gpu_surface_frame(native_sdk_gtk_host_t *host, uint64_t window_id, const char *label, size_t label_len) {
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    char *label_copy = label_len > 0 ? native_sdk_strndup(label, label_len) : NULL;
    native_sdk_gtk_native_view_t *view = native_sdk_find_native_view(win, label_copy);
    free(label_copy);
    if (!view || view->kind != NATIVE_SDK_GTK_VIEW_GPU_SURFACE || !view->widget) return 0;
    /* A runtime frame request is a producer on the surface's single
     * frame-event scheduler: redraw retained content and arm the next
     * grid-paced emission (folding into one already in flight). */
    gtk_widget_queue_draw(view->widget);
    native_sdk_gpu_surface_schedule_frame_emission(view);
    return 1;
}

int native_sdk_gtk_present_gpu_surface_pixels(native_sdk_gtk_host_t *host, uint64_t window_id, const char *label, size_t label_len, size_t width, size_t height, double scale, int has_dirty_rect, double dirty_x, double dirty_y, double dirty_width, double dirty_height, const uint8_t *rgba8, size_t rgba8_len) {
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    char *label_copy = label_len > 0 ? native_sdk_strndup(label, label_len) : NULL;
    native_sdk_gtk_native_view_t *view = native_sdk_find_native_view(win, label_copy);
    free(label_copy);
    if (!view || view->kind != NATIVE_SDK_GTK_VIEW_GPU_SURFACE || !view->widget) return 0;
    if (!rgba8 || width == 0 || height == 0) return 0;
    if (width > INT_MAX || height > INT_MAX) return 0;
    if (width > SIZE_MAX / height || width * height > SIZE_MAX / 4 || rgba8_len != width * height * 4) return 0;

    const int stride = cairo_format_stride_for_width(CAIRO_FORMAT_ARGB32, (int)width);
    if (stride <= 0) return 0;
    /* Decide whether retained pixels are complete before changing the
     * allocation or its metadata. A first or resized present must convert
     * the entire surface even if its producer supplies incremental damage. */
    const int retained_contents = native_sdk_gtk_pixels_can_reuse_buffer(
        view->gpu_argb,
        view->gpu_buf_width,
        view->gpu_buf_height,
        view->gpu_buf_stride,
        width,
        height,
        stride
    );
    if (!retained_contents) {
        if ((size_t)stride > SIZE_MAX / height) return 0;
        unsigned char *buffer = malloc((size_t)stride * height);
        if (!buffer) return 0;
        free(view->gpu_argb);
        view->gpu_argb = buffer;
        view->gpu_buf_width = (int)width;
        view->gpu_buf_height = (int)height;
        view->gpu_buf_stride = stride;
    }

    native_sdk_gtk_pixel_bounds_t conversion_bounds = native_sdk_gtk_pixels_full_bounds(width, height);
    if (retained_contents) {
        (void)native_sdk_gtk_pixels_dirty_bounds(
            width,
            height,
            has_dirty_rect,
            scale,
            dirty_x,
            dirty_y,
            dirty_width,
            dirty_height,
            &conversion_bounds
        );
    }
    native_sdk_gtk_pixels_convert(view->gpu_argb, (size_t)stride, rgba8, width, conversion_bounds);

    const size_t sample_index = ((height / 2) * width + width / 2) * 4;
    const uint8_t sr = rgba8[sample_index + 0];
    const uint8_t sg = rgba8[sample_index + 1];
    const uint8_t sb = rgba8[sample_index + 2];
    const uint8_t sa = rgba8[sample_index + 3];
    if (sr != 0 || sg != 0 || sb != 0) {
        view->gpu_nonblank = 1;
        view->gpu_sample_color = ((uint32_t)sa << 24) | ((uint32_t)sr << 16) | ((uint32_t)sg << 8) | (uint32_t)sb;
    }

    /* A present is the completion producer on the surface's single
     * frame-event scheduler: the completion event it arms is what
     * drives the runtime's frame loop (an armed animation presents,
     * this echo steps it again). The first present also retires the
     * placeholder pump — from here on frames exist only on demand. */
    const int first_present = !view->gpu_presented;
    view->gpu_presented = 1;
    if (first_present && win && !win->shown && !win->policy_hidden) {
        native_sdk_cancel_deferred_show(win);
        native_sdk_show_window_implicit(win);
        native_sdk_emit_window_frame(host, win, 1);
    }
    /* GTK discards queue_draw while a widget is unmapped. Map a deferred
     * first-present window above, then queue the draw that consumes the
     * newly installed canvas buffer. */
    gtk_widget_queue_draw(view->widget);
    native_sdk_gpu_surface_schedule_frame_emission(view);
    return 1;
}

int native_sdk_gtk_update_view(native_sdk_gtk_host_t *host, uint64_t window_id, const char *label, size_t label_len, int has_frame, double x, double y, double width, double height, int has_layer, int layer, int has_visible, int visible, int has_enabled, int enabled, int has_role, const char *role, size_t role_len, int has_accessibility_label, const char *accessibility_label, size_t accessibility_label_len, int has_text, const char *text, size_t text_len, int has_command, const char *command, size_t command_len) {
    if (!native_sdk_valid_native_view_strings(label_len,
            0,
            has_role ? role_len : 0,
            has_accessibility_label ? accessibility_label_len : 0,
            has_text ? text_len : 0,
            has_command ? command_len : 0)) return 0;
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    char *label_copy = label_len > 0 ? native_sdk_strndup(label, label_len) : NULL;
    native_sdk_gtk_native_view_t *view = native_sdk_find_native_view(win, label_copy);
    free(label_copy);
    if (!view || !view->widget) return 0;

    if (has_frame) {
        if (!native_sdk_valid_native_view_frame(x, y, width, height)) return 0;
        view->x = x;
        view->y = y;
        view->width = width;
        view->height = height;
        native_sdk_apply_native_view_frame(view);
    }
    if (has_layer) view->layer = layer;
    if (has_visible) view->visible = visible != 0;
    if (has_enabled) view->enabled = enabled != 0;
    if (has_role) native_sdk_replace_string(&view->role, role, role_len);
    if (has_accessibility_label) native_sdk_replace_string(&view->accessibility_label, accessibility_label, accessibility_label_len);
    if (has_text) {
        native_sdk_replace_string(&view->text, text, text_len);
        view->explicit_text = text_len > 0;
    }
    if (has_command) {
        native_sdk_replace_string(&view->command, command, command_len);
        native_sdk_configure_native_view_action(view);
    }

    int update_text = has_text || (has_role && !view->explicit_text);
    const char *display_text = has_text ? (view->text ? view->text : "") : native_sdk_native_display_text(view);
    if (has_visible || has_enabled || has_role || has_accessibility_label || update_text) native_sdk_apply_native_view_state(view, update_text, display_text);
    if (update_text && view->kind == NATIVE_SDK_GTK_VIEW_SEGMENTED_CONTROL) native_sdk_configure_native_view_action(view);
    if (has_layer) native_sdk_reorder_overlays(win);
    return 1;
}

int native_sdk_gtk_set_view_frame(native_sdk_gtk_host_t *host, uint64_t window_id, const char *label, size_t label_len, double x, double y, double width, double height) {
    return native_sdk_gtk_update_view(host, window_id, label, label_len, 1, x, y, width, height, 0, 0, 0, 1, 0, 1, 0, "", 0, 0, "", 0, 0, "", 0, 0, "", 0);
}

int native_sdk_gtk_set_view_visible(native_sdk_gtk_host_t *host, uint64_t window_id, const char *label, size_t label_len, int visible) {
#if NATIVE_SDK_HAS_WEBKITGTK
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    char *name = label_len ? native_sdk_strndup(label, label_len) : NULL;
    native_sdk_gtk_webview_t *child = native_sdk_find_webview(win, name);
    free(name);
    if (child && child->web_view) {
        GtkWidget *widget = GTK_WIDGET(child->web_view);
        GtkWidget *focus = gtk_window_get_focus(GTK_WINDOW(win->gtk_window));
        int focused = focus && (focus == widget || gtk_widget_is_ancestor(focus, widget));
        gtk_widget_set_visible(widget, visible != 0);
        if (!visible && focused && win->web_view) gtk_widget_grab_focus(GTK_WIDGET(win->web_view));
        return 1;
    }
#endif
    return native_sdk_gtk_update_view(host, window_id, label, label_len, 0, 0, 0, 0, 0, 0, 0, 1, visible, 0, 1, 0, "", 0, 0, "", 0, 0, "", 0, 0, "", 0);
}

int native_sdk_gtk_focus_view(native_sdk_gtk_host_t *host, uint64_t window_id, const char *label, size_t label_len) {
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    char *label_copy = label_len > 0 ? native_sdk_strndup(label, label_len) : NULL;
    if (!win) {
        free(label_copy);
        return 0;
    }
    if (label_copy && strcmp(label_copy, "main") == 0) {
        /* Peek, never ensure: focusing cannot mean "start a web page",
         * so a still-lazy main WebView is an honest failure. */
        GtkWidget *widget = win->web_view ? GTK_WIDGET(win->web_view) : NULL;
        free(label_copy);
        if (!widget || !gtk_widget_get_visible(widget) || !gtk_widget_get_sensitive(widget)) return 0;
        return gtk_widget_grab_focus(widget) ? 1 : 0;
    }
    native_sdk_gtk_webview_t *webview = native_sdk_find_webview(win, label_copy);
    if (webview && webview->web_view) {
        GtkWidget *widget = GTK_WIDGET(webview->web_view);
        free(label_copy);
        if (!gtk_widget_get_visible(widget) || !gtk_widget_get_sensitive(widget)) return 0;
        return gtk_widget_grab_focus(widget) ? 1 : 0;
    }
    native_sdk_gtk_native_view_t *view = native_sdk_find_native_view(win, label_copy);
    free(label_copy);
    if (!view || !view->widget || !gtk_widget_get_visible(view->widget) || !gtk_widget_get_sensitive(view->widget)) return 0;
    return gtk_widget_grab_focus(view->widget) ? 1 : 0;
}

int native_sdk_gtk_close_view(native_sdk_gtk_host_t *host, uint64_t window_id, const char *label, size_t label_len) {
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    char *label_copy = label_len > 0 ? native_sdk_strndup(label, label_len) : NULL;
    native_sdk_gtk_native_view_t *view = native_sdk_find_native_view(win, label_copy);
    free(label_copy);
    if (!view || !view->widget) return 0;
    native_sdk_clear_native_view(win, view);
    native_sdk_reorder_overlays(win);
    return 1;
}

int native_sdk_gtk_create_webview(native_sdk_gtk_host_t *host, uint64_t window_id, const char *label, size_t label_len, const char *url, size_t url_len, double x, double y, double width, double height, int layer, int transparent, int bridge_enabled) {
#if !NATIVE_SDK_HAS_WEBKITGTK
    /* Web layer compiled out: creation honestly fails (the runtime's
     * gate reports error.WebViewLayerNotBuilt before ever calling in). */
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    (void)url;
    (void)url_len;
    (void)x;
    (void)y;
    (void)width;
    (void)height;
    (void)layer;
    (void)transparent;
    (void)bridge_enabled;
    return 0;
#else
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    if (!win || !win->stack_root || label_len == 0 || url_len == 0 || !native_sdk_valid_webview_frame(x, y, width, height)) return 0;
    if (win->webview_count >= NATIVE_SDK_MAX_WEBVIEWS) return 0;

    char *label_copy = native_sdk_strndup(label, label_len);
    char *url_copy = native_sdk_strndup(url, url_len);
    if (!label_copy || !url_copy) {
        free(label_copy);
        free(url_copy);
        return 0;
    }
    if (native_sdk_find_webview(win, label_copy) || !native_sdk_allows_view_url(host, label_copy, url_copy) || !native_sdk_web_sandbox_ready(host, win->gtk_window, 1)) {
        free(label_copy);
        free(url_copy);
        return 0;
    }

    WebKitUserContentManager *manager = webkit_user_content_manager_new();
    if ((bridge_enabled & 1) != 0) {
        g_signal_connect(manager, "script-message-received::nativeSdkBridge", G_CALLBACK(on_bridge_message), win);
        webkit_user_content_manager_register_script_message_handler(manager, "nativeSdkBridge", NULL);
        WebKitUserScript *script = webkit_user_script_new(
            native_sdk_bridge_script(),
            WEBKIT_USER_CONTENT_INJECT_TOP_FRAME,
            WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START,
            NULL, NULL);
        webkit_user_content_manager_add_script(manager, script);
        webkit_user_script_unref(script);
    }
    WebKitWebView *web_view = native_sdk_new_web_view(host, manager);
    g_object_unref(manager);
    if (!web_view) {
        free(label_copy);
        free(url_copy);
        return 0;
    }
    /* A child webview can be the FIRST WebView a canvas-first app ever
     * creates (the window's main WebView stays lazy), so it must be able
     * to claim the zero:// scheme registration itself before its first
     * load resolves an asset URL. */
    native_sdk_register_zero_scheme(host, web_view);

    native_sdk_gtk_webview_t *webview = &win->webviews[win->webview_count++];
    memset(webview, 0, sizeof(*webview));
    webview->label = label_copy;
    webview->web_view = web_view;
    webview->x = x;
    webview->y = y;
    webview->width = width;
    webview->height = height;
    webview->layer = layer;
    webview->transparent = transparent != 0;
    webview->bridge_enabled = (bridge_enabled & 1) != 0;
    webview->content_manager = manager;
    native_sdk_watch_webview_pointer_focus(win, web_view);
    if ((bridge_enabled & 2) != 0) native_sdk_install_webview_window_drag(win, web_view);
    native_sdk_apply_webview_frame(webview);
    gtk_overlay_add_overlay(GTK_OVERLAY(win->stack_root), GTK_WIDGET(web_view));
    if (transparent) {
        GdkRGBA transparent_color = {0, 0, 0, 0};
        webkit_web_view_set_background_color(web_view, &transparent_color);
    }
    native_sdk_reorder_overlays(win);
    g_signal_connect(web_view, "decide-policy", G_CALLBACK(on_decide_policy), win);
    g_signal_connect(web_view, "create", G_CALLBACK(on_webview_create), win);
    g_signal_connect(web_view, "web-process-terminated", G_CALLBACK(native_sdk_web_process_terminated), win);
    webview->provisional = 1;
    g_signal_connect(web_view, "load-changed", G_CALLBACK(native_sdk_child_load_changed), win);
    g_signal_connect(web_view, "load-failed", G_CALLBACK(native_sdk_child_load_failed), win);
    g_signal_connect(web_view, "load-failed-with-tls-errors", G_CALLBACK(native_sdk_child_tls_failed), win);
    g_signal_connect(web_view, "notify::title", G_CALLBACK(native_sdk_report_navigation), win);
    g_signal_connect(web_view, "notify::uri", G_CALLBACK(native_sdk_report_navigation), win);
    g_object_set_data(G_OBJECT(web_view), "native-sdk-history-window", win);
    g_signal_connect_object(webkit_web_view_get_back_forward_list(web_view), "changed",
        G_CALLBACK(native_sdk_history_changed), web_view, 0);
    webview->url = url_copy;
    webkit_web_view_load_uri(web_view, url_copy);
    return 1;
#endif
}

int native_sdk_gtk_set_webview_frame(native_sdk_gtk_host_t *host, uint64_t window_id, const char *label, size_t label_len, double x, double y, double width, double height) {
#if !NATIVE_SDK_HAS_WEBKITGTK
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    (void)x;
    (void)y;
    (void)width;
    (void)height;
    return 0;
#else
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    char *label_copy = label_len > 0 ? native_sdk_strndup(label, label_len) : NULL;
    /* Placing the main WebView is a materializing operation (the AppKit
     * host's setWebViewFrameInWindow: ensures the same way): the runtime
     * only positions "main" for scenes that declare a main webview view. */
    if (label_copy && strcmp(label_copy, "main") == 0 && native_sdk_valid_webview_frame(x, y, width, height) && native_sdk_ensure_main_webview(win)) {
        GtkWidget *widget = GTK_WIDGET(win->web_view);
        gtk_widget_set_halign(widget, GTK_ALIGN_START);
        gtk_widget_set_valign(widget, GTK_ALIGN_START);
        gtk_widget_set_margin_start(widget, native_sdk_webview_coord(x));
        gtk_widget_set_margin_top(widget, native_sdk_webview_coord(y));
        gtk_widget_set_size_request(widget, native_sdk_webview_extent(width), native_sdk_webview_extent(height));
        free(label_copy);
        return 1;
    }
    native_sdk_gtk_webview_t *webview = native_sdk_find_webview(win, label_copy);
    free(label_copy);
    if (!webview || !native_sdk_valid_webview_frame(x, y, width, height)) return 0;
    webview->x = x;
    webview->y = y;
    webview->width = width;
    webview->height = height;
    native_sdk_apply_webview_frame(webview);
    return 1;
#endif
}

int native_sdk_gtk_webview_action(native_sdk_gtk_host_t *host, uint64_t window_id, const char *label, size_t label_len, int action) {
#if !NATIVE_SDK_HAS_WEBKITGTK
    (void)host; (void)window_id; (void)label; (void)label_len; (void)action;
    return 0;
#else
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    char *name = label_len ? native_sdk_strndup(label, label_len) : NULL;
    native_sdk_gtk_webview_t *child = native_sdk_find_webview(win, name);
    free(name);
    if (!child || !child->web_view) return 0;
    WebKitWebView *view = child->web_view;
    switch (action) {
        case NATIVE_SDK_GO_BACK: if (webkit_web_view_can_go_back(view)) webkit_web_view_go_back(view); break;
        case NATIVE_SDK_GO_FORWARD: if (webkit_web_view_can_go_forward(view)) webkit_web_view_go_forward(view); break;
        case NATIVE_SDK_STOP:
            if (child->loading) webkit_web_view_stop_loading(view);
            break;
        case NATIVE_SDK_RELOAD:
            if (child->failed_uri) webkit_web_view_load_uri(view, child->failed_uri);
            else if (child->reported_uri) webkit_web_view_reload(view);
            else webkit_web_view_load_uri(view, child->url);
            break;
        default: return 0;
    }
    return 1;
#endif
}

int native_sdk_gtk_navigate_webview(native_sdk_gtk_host_t *host, uint64_t window_id, const char *label, size_t label_len, const char *url, size_t url_len) {
#if !NATIVE_SDK_HAS_WEBKITGTK
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    (void)url;
    (void)url_len;
    return 0;
#else
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    char *label_copy = label_len > 0 ? native_sdk_strndup(label, label_len) : NULL;
    char *url_copy = url_len > 0 ? native_sdk_strndup(url, url_len) : NULL;
    native_sdk_gtk_webview_t *webview = native_sdk_find_webview(win, label_copy);
    if (!webview || !url_copy || !native_sdk_allows_view_url(host, label_copy, url_copy)) {
        free(label_copy);
        free(url_copy);
        return 0;
    }
    free(webview->url);
    webview->url = url_copy;
    webkit_web_view_load_uri(webview->web_view, url_copy);
    free(label_copy);
    return 1;
#endif
}

int native_sdk_gtk_reload_webview(native_sdk_gtk_host_t *host, uint64_t window_id, const char *label, size_t label_len) {
#if !NATIVE_SDK_HAS_WEBKITGTK
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    return 0;
#else
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    if (!win || label_len == 0) return 0;
    char *label_copy = native_sdk_strndup(label, label_len);
    if (!label_copy) return 0;
    int reloaded = 0;
    if (strcmp(label_copy, "main") == 0 && !win->web_view && win->has_blocked_load) {
        /* A load the sandbox check turned away: load it again, which
         * checks again (and reports launch_failed again if it still
         * cannot start). The load replaces the kept copy, so it works
         * from its own. */
        char *blocked_source = win->blocked_source;
        char *blocked_root = win->blocked_asset_root;
        char *blocked_entry = win->blocked_asset_entry;
        char *blocked_origin = win->blocked_asset_origin;
        const size_t blocked_len = win->blocked_source_len;
        const int blocked_kind = win->blocked_source_kind;
        const int blocked_fallback = win->blocked_spa_fallback;
        win->blocked_source = win->blocked_asset_root = win->blocked_asset_entry = win->blocked_asset_origin = NULL;
        win->has_blocked_load = 0;
        native_sdk_gtk_load_window_webview(host, window_id, blocked_source ? blocked_source : "", blocked_source ? blocked_len : 0, blocked_kind,
            blocked_root ? blocked_root : "", blocked_root ? strlen(blocked_root) : 0,
            blocked_entry ? blocked_entry : "", blocked_entry ? strlen(blocked_entry) : 0,
            blocked_origin ? blocked_origin : "", blocked_origin ? strlen(blocked_origin) : 0,
            blocked_fallback);
        free(blocked_source);
        free(blocked_root);
        free(blocked_entry);
        free(blocked_origin);
        reloaded = 1;
    } else if (strcmp(label_copy, "main") == 0) {
        if (win->web_view && win->main_source) {
            if (win->main_source_kind == 1) {
                webkit_web_view_load_uri(win->web_view, win->main_source);
            } else if (win->main_source_kind == 2 && win->asset_origin && win->asset_entry) {
                char *uri = g_strdup_printf("%s/%s", win->asset_origin, win->asset_entry);
                webkit_web_view_load_uri(win->web_view, uri);
                g_free(uri);
            } else {
                webkit_web_view_load_html(win->web_view, win->main_source, "zero://inline");
            }
            reloaded = 1;
        }
    } else {
        native_sdk_gtk_webview_t *webview = native_sdk_find_webview(win, label_copy);
        if (webview && webview->web_view && webview->url) {
            webkit_web_view_load_uri(webview->web_view, webview->url);
            reloaded = 1;
        }
    }
    free(label_copy);
    return reloaded;
#endif
}

int native_sdk_gtk_set_webview_zoom(native_sdk_gtk_host_t *host, uint64_t window_id, const char *label, size_t label_len, double zoom) {
#if !NATIVE_SDK_HAS_WEBKITGTK
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    (void)zoom;
    return 0;
#else
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    char *label_copy = label_len > 0 ? native_sdk_strndup(label, label_len) : NULL;
    if (label_copy && strcmp(label_copy, "main") == 0 && zoom >= 0.25 && zoom <= 5.0 && native_sdk_ensure_main_webview(win)) {
        webkit_web_view_set_zoom_level(win->web_view, zoom);
        native_sdk_remember_webview_app_zoom(win->web_view, zoom);
        free(label_copy);
        return 1;
    }
    native_sdk_gtk_webview_t *webview = native_sdk_find_webview(win, label_copy);
    free(label_copy);
    if (!webview || !webview->web_view || zoom < 0.25 || zoom > 5.0) return 0;
    webkit_web_view_set_zoom_level(webview->web_view, zoom);
    native_sdk_remember_webview_app_zoom(webview->web_view, zoom);
    return 1;
#endif
}

int native_sdk_gtk_set_webview_layer(native_sdk_gtk_host_t *host, uint64_t window_id, const char *label, size_t label_len, int layer) {
#if !NATIVE_SDK_HAS_WEBKITGTK
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    (void)layer;
    return 0;
#else
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    char *label_copy = label_len > 0 ? native_sdk_strndup(label, label_len) : NULL;
    if (label_copy && strcmp(label_copy, "main") == 0 && native_sdk_ensure_main_webview(win)) {
        free(label_copy);
        win->main_webview_layer = layer;
        native_sdk_reorder_overlays(win);
        return 1;
    }
    native_sdk_gtk_webview_t *webview = native_sdk_find_webview(win, label_copy);
    free(label_copy);
    if (!webview || !webview->web_view) return 0;
    webview->layer = layer;
    native_sdk_reorder_overlays(win);
    return 1;
#endif
}

/* No stub needed: a stub build can never create a webview, so the label
 * scan below is honestly empty and every close answers 0. */
int native_sdk_gtk_close_webview(native_sdk_gtk_host_t *host, uint64_t window_id, const char *label, size_t label_len) {
    native_sdk_gtk_window_t *win = native_sdk_find_window(host, window_id);
    char *label_copy = label_len > 0 ? native_sdk_strndup(label, label_len) : NULL;
    if (!win || !label_copy) {
        free(label_copy);
        return 0;
    }
    for (int i = 0; i < win->webview_count; i++) {
        if (win->webviews[i].label && strcmp(win->webviews[i].label, label_copy) == 0) {
#if NATIVE_SDK_HAS_WEBKITGTK
            native_sdk_end_view_downloads(host, window_id, label_copy);
#endif
            free(label_copy);
            native_sdk_remove_webview_at(win, i);
            return 1;
        }
    }
    free(label_copy);
    return 0;
}

int native_sdk_gtk_open_external_url(native_sdk_gtk_host_t *host, const char *url, size_t url_len) {
    if (!host || !url || url_len == 0) return 0;
    char *url_copy = native_sdk_strndup(url, url_len);
    if (!url_copy) return 0;
    native_sdk_open_external_uri(native_sdk_parent_window(host), url_copy);
    free(url_copy);
    return 1;
}

int native_sdk_gtk_reveal_path(native_sdk_gtk_host_t *host, const char *path, size_t path_len) {
    if (!host || !path || path_len == 0) return 0;
    char *path_copy = native_sdk_strndup(path, path_len);
    if (!path_copy) return 0;
    char *target = NULL;
    if (g_file_test(path_copy, G_FILE_TEST_IS_DIR)) {
        target = g_strdup(path_copy);
    } else {
        target = g_path_get_dirname(path_copy);
    }
    free(path_copy);
    if (!target) return 0;
    char *uri = g_filename_to_uri(target, NULL, NULL);
    g_free(target);
    if (!uri) return 0;
    native_sdk_open_external_uri(native_sdk_parent_window(host), uri);
    g_free(uri);
    return 1;
}

/* An installed application by its desktop-file id, as
 * native_sdk_gtk_default_app reports it. GDesktopAppInfo would look the id
 * up directly, but its header ships in gio-unix-2.0, which GTK's cflags do
 * not carry. */
static GAppInfo *native_sdk_app_info_for_id(const char *id) {
    GList *apps = g_app_info_get_all();
    GAppInfo *found = NULL;
    for (GList *item = apps; item && !found; item = item->next) {
        const char *info_id = g_app_info_get_id(G_APP_INFO(item->data));
        if (info_id && strcmp(info_id, id) == 0) found = g_object_ref(G_APP_INFO(item->data));
    }
    g_list_free_full(apps, g_object_unref);
    return found;
}

/* Open a file or folder by its association, or with the application
 * `app` names (a desktop-file id). The launch context carries the startup
 * or activation token, so the opened window can take focus. Inside a
 * Flatpak or Snap sandbox GIO hands a launch by association to the
 * OpenURI portal, which may ask the user to pick an app; that is the only
 * way a sandboxed process reaches the host's applications. Returns 1 when
 * the launch started, -1 when the path does not exist, -2 when no handler
 * applies, -3 when access is denied, -4 for other failures, and 0 for an
 * invalid call. */
int native_sdk_gtk_open_path(native_sdk_gtk_host_t *host, const char *path, size_t path_len, const char *app, size_t app_len) {
    if (!host || !path || path_len == 0 || (!app && app_len > 0)) return 0;
    char *path_copy = native_sdk_strndup(path, path_len);
    if (!path_copy) return -4;
    if (!g_file_test(path_copy, G_FILE_TEST_EXISTS)) {
        free(path_copy);
        return -1;
    }
    GFile *file = g_file_new_for_path(path_copy);
    free(path_copy);
    char *uri = g_file_get_uri(file);
    g_object_unref(file);
    if (!uri) return -4;
    GAppInfo *info = NULL;
    if (app_len > 0) {
        char *app_copy = native_sdk_strndup(app, app_len);
        if (app_copy) info = native_sdk_app_info_for_id(app_copy);
        free(app_copy);
        if (!info) {
            g_free(uri);
            return -2;
        }
    }
    GdkDisplay *display = gdk_display_get_default();
    GdkAppLaunchContext *launch_context = display ? gdk_display_get_app_launch_context(display) : NULL;
    GAppLaunchContext *context = launch_context ? G_APP_LAUNCH_CONTEXT(launch_context) : NULL;
    GError *error = NULL;
    gboolean launched;
    if (info) {
        GList uris = { .data = uri, .next = NULL, .prev = NULL };
        launched = g_app_info_launch_uris(info, &uris, context, &error);
        g_object_unref(info);
    } else {
        launched = g_app_info_launch_default_for_uri(uri, context, &error);
    }
    g_free(uri);
    if (launch_context) g_object_unref(launch_context);
    if (launched) return 1;
    int result = -4;
    if (error && error->domain == G_IO_ERROR) {
        if (error->code == G_IO_ERROR_NOT_SUPPORTED) result = -2;
        else if (error->code == G_IO_ERROR_NOT_FOUND) result = -1;
        else if (error->code == G_IO_ERROR_PERMISSION_DENIED) result = -3;
    }
    if (error) {
        g_warning("failed to open path: %s", error->message);
        g_error_free(error);
    }
    return result;
}

/* The desktop-file id of the application registered for URLs with
 * `scheme` (for https, the default browser). Returns 1 with the id in
 * `buffer`, -1 when none is registered, -2 for other failures, and 0 for
 * an invalid call. */
int native_sdk_gtk_default_app(native_sdk_gtk_host_t *host, const char *scheme, size_t scheme_len, char *buffer, size_t buffer_len, size_t *out_len) {
    if (!host || !scheme || scheme_len == 0 || !buffer || !out_len) return 0;
    *out_len = 0;
    char *scheme_copy = native_sdk_strndup(scheme, scheme_len);
    if (!scheme_copy) return -2;
    GAppInfo *info = g_app_info_get_default_for_uri_scheme(scheme_copy);
    free(scheme_copy);
    if (!info) return -1;
    const char *id = g_app_info_get_id(info);
    int result = -1;
    if (id && id[0]) {
        size_t len = strlen(id);
        if (len > buffer_len) {
            result = -2;
        } else {
            memcpy(buffer, id, len);
            *out_len = len;
            result = 1;
        }
    }
    g_object_unref(info);
    return result;
}

/* The running library's version, which can be newer than the headers
 * this host was built against. */
int native_sdk_gtk_web_engine_version(native_sdk_gtk_host_t *host, char *buffer, size_t buffer_len, size_t *out_len) {
    if (!host || !buffer || !out_len) return 0;
    *out_len = 0;
#if NATIVE_SDK_HAS_WEBKITGTK
    const int written = snprintf(buffer, buffer_len, "%u.%u.%u", webkit_get_major_version(), webkit_get_minor_version(), webkit_get_micro_version());
    if (written < 0 || (size_t)written >= buffer_len) return 0;
    *out_len = (size_t)written;
#endif
    return 1;
}

/* A notification click. A click on the notification itself brings the
 * app forward, as it does on every desktop; an action button only
 * dispatches. A window the app hid stays hidden: the app decides through
 * its activation command. The binding lookup happens in the platform
 * layer, which drops tokens it does not know. */
static void native_sdk_notification_action_activated(GSimpleAction *action, GVariant *parameter, gpointer data) {
    (void)action;
    native_sdk_gtk_host_t *host = data;
    if (!host || !parameter || !g_variant_is_of_type(parameter, G_VARIANT_TYPE_STRING)) return;
    const char *target = g_variant_get_string(parameter, NULL);
    int kind;
    const char *token;
    if (g_str_has_prefix(target, "body:")) {
        kind = 0;
        token = target + 5;
    } else if (g_str_has_prefix(target, "action:")) {
        kind = 1;
        token = target + 7;
    } else {
        return;
    }
    if (kind == 0) {
        native_sdk_gtk_window_t *main_window = native_sdk_find_window(host, 1);
        if (main_window && main_window->gtk_window && gtk_widget_get_visible(GTK_WIDGET(main_window->gtk_window))) {
            gtk_window_present(main_window->gtk_window);
        }
    }
    const size_t token_len = strlen(token);
    if (token_len == 0) return;
    native_sdk_emit(host, (native_sdk_gtk_event_t){
        .kind = NATIVE_SDK_GTK_EVENT_NOTIFICATION_ACTIVATION,
        .window_id = 1,
        .command_name = token,
        .command_name_len = token_len,
        .notification_activation = kind,
    });
}

static int native_sdk_ensure_notification_action(native_sdk_gtk_host_t *host) {
    GActionMap *map = G_ACTION_MAP(host->app);
    if (g_action_map_lookup_action(map, native_sdk_notification_action_name)) return 1;
    GSimpleAction *action = g_simple_action_new(
        native_sdk_notification_action_name, G_VARIANT_TYPE_STRING);
    if (!action) return 0;
    g_signal_connect(action, "activate", G_CALLBACK(native_sdk_notification_action_activated), host);
    g_action_map_add_action(map, G_ACTION(action));
    g_object_unref(action);
    return 1;
}

/* token: the opaque binding the platform layer created for this
 * notification's commands; empty when it carries none. */
int native_sdk_gtk_show_notification(native_sdk_gtk_host_t *host, const char *title, size_t title_len, const char *subtitle, size_t subtitle_len, const char *body, size_t body_len, const char *notification_id, size_t notification_id_len, const char *action_label, size_t action_label_len, const char *token, size_t token_len) {
    if (!host || !host->app || !title || title_len == 0) return 0;
    if ((subtitle_len > 0 && !subtitle) || (body_len > 0 && !body) ||
        (notification_id_len > 0 && !notification_id) ||
        (action_label_len > 0 && !action_label) ||
        (token_len > 0 && !token)) return 0;
    if (!native_sdk_ensure_notification_action(host)) return 0;
    char *title_copy = native_sdk_strndup(title, title_len);
    if (!title_copy) return 0;

    GNotification *notification = g_notification_new(title_copy);
    free(title_copy);
    if (!notification) return 0;

    size_t message_len = subtitle_len + body_len + ((subtitle_len > 0 && body_len > 0) ? 1 : 0);
    if (message_len > 0) {
        char *message = malloc(message_len + 1);
        if (!message) {
            g_object_unref(notification);
            return 0;
        }
        size_t offset = 0;
        if (subtitle && subtitle_len > 0) {
            memcpy(message + offset, subtitle, subtitle_len);
            offset += subtitle_len;
        }
        if (subtitle_len > 0 && body_len > 0) message[offset++] = '\n';
        if (body && body_len > 0) {
            memcpy(message + offset, body, body_len);
            offset += body_len;
        }
        message[offset] = '\0';
        g_notification_set_body(notification, message);
        free(message);
    }

    char *token_copy = token_len > 0 ? native_sdk_strndup(token, token_len) : NULL;
    if (token_len > 0 && !token_copy) {
        g_object_unref(notification);
        return 0;
    }
    /* Every notification routes its body click to the app, even without a
     * command: without a default action the shell activates the
     * GApplication, which the host does not turn into presenting the
     * window. */
    char *body_target = g_strconcat("body:", token_copy ? token_copy : "", NULL);
    g_notification_set_default_action_and_target_value(notification,
        "app.native-sdk-notification-action", g_variant_new_string(body_target));
    g_free(body_target);
    if (action_label_len > 0 && token_copy) {
        char *label_copy = native_sdk_strndup(action_label, action_label_len);
        char *action_target = g_strconcat("action:", token_copy, NULL);
        if (!label_copy) {
            g_free(action_target);
            free(token_copy);
            g_object_unref(notification);
            return 0;
        }
        g_notification_add_button_with_target_value(notification, label_copy,
            "app.native-sdk-notification-action", g_variant_new_string(action_target));
        g_free(action_target);
        free(label_copy);
    }
    free(token_copy);

    char *id_copy = notification_id_len > 0 ? native_sdk_strndup(notification_id, notification_id_len) : NULL;
    if (notification_id_len > 0 && !id_copy) {
        g_object_unref(notification);
        return 0;
    }
    g_application_send_notification(G_APPLICATION(host->app), id_copy, notification);
    free(id_copy);
    g_object_unref(notification);
    return 1;
}

static char *native_sdk_recent_bookmarks_path(void) {
    const char *data_dir = g_get_user_data_dir();
    if (!data_dir || data_dir[0] == '\0') return NULL;
    if (g_mkdir_with_parents(data_dir, 0700) != 0) return NULL;
    return g_build_filename(data_dir, "recently-used.xbel", NULL);
}

static const char *native_sdk_recent_app_name(native_sdk_gtk_host_t *host) {
    if (host && host->app_name && host->app_name[0] != '\0') return host->app_name;
    const char *application_name = g_get_application_name();
    if (application_name && application_name[0] != '\0') return application_name;
    return "native-sdk";
}

static GBookmarkFile *native_sdk_load_recent_bookmarks(char **out_path) {
    *out_path = native_sdk_recent_bookmarks_path();
    if (!*out_path) return NULL;

    GBookmarkFile *bookmarks = g_bookmark_file_new();
    if (!bookmarks) {
        g_free(*out_path);
        *out_path = NULL;
        return NULL;
    }

    GError *error = NULL;
    if (!g_bookmark_file_load_from_file(bookmarks, *out_path, &error)) {
        gboolean missing = error && g_error_matches(error, G_FILE_ERROR, G_FILE_ERROR_NOENT);
        if (error) g_error_free(error);
        if (!missing) {
            g_bookmark_file_free(bookmarks);
            g_free(*out_path);
            *out_path = NULL;
            return NULL;
        }
    }

    return bookmarks;
}

static int native_sdk_write_recent_bookmarks(GBookmarkFile *bookmarks, const char *path) {
    GError *error = NULL;
    gboolean ok = g_bookmark_file_to_file(bookmarks, path, &error);
    if (error) g_error_free(error);
    return ok ? 1 : 0;
}

int native_sdk_gtk_add_recent_document(native_sdk_gtk_host_t *host, const char *path, size_t path_len) {
    if (!host || !path || path_len == 0) return 0;
    char *path_copy = native_sdk_strndup(path, path_len);
    if (!path_copy) return 0;

    char *uri = g_filename_to_uri(path_copy, NULL, NULL);
    if (!uri) {
        free(path_copy);
        return 0;
    }

    char *bookmarks_path = NULL;
    GBookmarkFile *bookmarks = native_sdk_load_recent_bookmarks(&bookmarks_path);
    if (!bookmarks) {
        g_free(uri);
        free(path_copy);
        return 0;
    }

    char *title = g_path_get_basename(path_copy);
    if (title && g_utf8_validate(title, -1, NULL)) {
        g_bookmark_file_set_title(bookmarks, uri, title);
    }
    g_free(title);

    gboolean uncertain = FALSE;
    char *content_type = g_content_type_guess(path_copy, NULL, 0, &uncertain);
    (void)uncertain;
    char *mime_type = content_type ? g_content_type_get_mime_type(content_type) : NULL;
    g_bookmark_file_set_mime_type(bookmarks, uri, mime_type ? mime_type : "application/octet-stream");
    g_free(mime_type);
    g_free(content_type);

    g_bookmark_file_add_application(bookmarks, uri, native_sdk_recent_app_name(host), NULL);
    int ok = native_sdk_write_recent_bookmarks(bookmarks, bookmarks_path);

    g_bookmark_file_free(bookmarks);
    g_free(bookmarks_path);
    g_free(uri);
    free(path_copy);
    return ok;
}

int native_sdk_gtk_clear_recent_documents(native_sdk_gtk_host_t *host) {
    if (!host) return 0;
    char *bookmarks_path = NULL;
    GBookmarkFile *bookmarks = native_sdk_load_recent_bookmarks(&bookmarks_path);
    if (!bookmarks) return 0;

    const char *app_name = native_sdk_recent_app_name(host);
    gsize uri_count = 0;
    char **uris = g_bookmark_file_get_uris(bookmarks, &uri_count);
    int changed = 0;

    for (gsize i = 0; uris && i < uri_count; i++) {
        GError *remove_error = NULL;
        if (g_bookmark_file_remove_application(bookmarks, uris[i], app_name, &remove_error)) {
            changed = 1;

            GError *apps_error = NULL;
            gsize app_count = 0;
            char **apps = g_bookmark_file_get_applications(bookmarks, uris[i], &app_count, &apps_error);
            if (!apps_error && app_count == 0) {
                GError *item_error = NULL;
                (void)g_bookmark_file_remove_item(bookmarks, uris[i], &item_error);
                if (item_error) g_error_free(item_error);
            }
            if (apps_error) g_error_free(apps_error);
            g_strfreev(apps);
        }
        if (remove_error) g_error_free(remove_error);
    }

    g_strfreev(uris);
    int ok = changed ? native_sdk_write_recent_bookmarks(bookmarks, bookmarks_path) : 1;
    g_bookmark_file_free(bookmarks);
    g_free(bookmarks_path);
    return ok;
}

typedef struct native_sdk_secret_schema_attribute {
    const char *name;
    int type;
} native_sdk_secret_schema_attribute_t;

typedef struct native_sdk_secret_schema {
    const char *name;
    int flags;
    native_sdk_secret_schema_attribute_t attributes[32];
} native_sdk_secret_schema_t;

typedef gboolean (*native_sdk_secret_password_store_sync_fn)(const native_sdk_secret_schema_t *schema, const char *collection, const char *label, const char *password, GCancellable *cancellable, GError **error, ...);
typedef char *(*native_sdk_secret_password_lookup_sync_fn)(const native_sdk_secret_schema_t *schema, GCancellable *cancellable, GError **error, ...);
typedef gboolean (*native_sdk_secret_password_clear_sync_fn)(const native_sdk_secret_schema_t *schema, GCancellable *cancellable, GError **error, ...);

typedef struct native_sdk_secret_api {
    int attempted;
    void *handle;
    native_sdk_secret_password_store_sync_fn store_sync;
    native_sdk_secret_password_lookup_sync_fn lookup_sync;
    native_sdk_secret_password_clear_sync_fn clear_sync;
} native_sdk_secret_api_t;

static native_sdk_secret_api_t native_sdk_secret_api = {0};

#ifdef NATIVE_SDK_CREDENTIAL_TEST
// Exercise the libsecret path without a keyring, a session bus or a display.
static gboolean test_secret_store(const native_sdk_secret_schema_t *schema, const char *collection, const char *label, const char *password, GCancellable *cancellable, GError **error, ...) {
    return FALSE; // No GError.
}
static char *test_secret_lookup(const native_sdk_secret_schema_t *schema, GCancellable *cancellable, GError **error, ...) {
    *error = g_error_new_literal(g_quark_from_static_string("test-locked"), 0, "Collection LOCKED");
    return NULL;
}
static gboolean test_secret_clear(const native_sdk_secret_schema_t *schema, GCancellable *cancellable, GError **error, ...) {
    *error = g_error_new_literal(g_quark_from_static_string("test-store"), -17, "Operation failed");
    return FALSE;
}
void native_sdk_test_secret_api(int available) {
    native_sdk_secret_api = (native_sdk_secret_api_t){
        .attempted = 1,
        .handle = available ? &native_sdk_secret_api : NULL,
        .store_sync = test_secret_store,
        .lookup_sync = test_secret_lookup,
        .clear_sync = test_secret_clear,
    };
}
#endif

static const native_sdk_secret_schema_t native_sdk_credential_schema = {
    "dev.native_sdk.Credential",
    0,
    {
        { "service", 0 },
        { "account", 0 },
        { NULL, 0 },
    },
};

static void *native_sdk_dlsym(void *handle, const char *name) {
    dlerror();
    void *symbol = dlsym(handle, name);
    return dlerror() ? NULL : symbol;
}

static native_sdk_secret_api_t *native_sdk_load_secret_api(void) {
    if (native_sdk_secret_api.attempted) return native_sdk_secret_api.handle ? &native_sdk_secret_api : NULL;
    native_sdk_secret_api.attempted = 1;

    void *handle = dlopen("libsecret-1.so.0", RTLD_NOW | RTLD_LOCAL);
    if (!handle) handle = dlopen("libsecret-1.so", RTLD_NOW | RTLD_LOCAL);
    if (!handle) return NULL;

    native_sdk_secret_api.store_sync = (native_sdk_secret_password_store_sync_fn)native_sdk_dlsym(handle, "secret_password_store_sync");
    native_sdk_secret_api.lookup_sync = (native_sdk_secret_password_lookup_sync_fn)native_sdk_dlsym(handle, "secret_password_lookup_sync");
    native_sdk_secret_api.clear_sync = (native_sdk_secret_password_clear_sync_fn)native_sdk_dlsym(handle, "secret_password_clear_sync");
    if (!native_sdk_secret_api.store_sync || !native_sdk_secret_api.lookup_sync || !native_sdk_secret_api.clear_sync) {
        dlclose(handle);
        memset(&native_sdk_secret_api, 0, sizeof(native_sdk_secret_api));
        native_sdk_secret_api.attempted = 1;
        return NULL;
    }

    native_sdk_secret_api.handle = handle;
    return &native_sdk_secret_api;
}

static void native_sdk_secure_gfree(char *bytes, size_t len) {
    if (!bytes) return;
    volatile char *cursor = bytes;
    for (size_t i = 0; i < len; i++) cursor[i] = 0;
    g_free(bytes);
}

static const char native_sdk_credential_bytes_prefix[] = "native-sdk:bytes:v1:";

/* libsecret reports a locked collection through GError rather than a
 * dedicated return value. Keep that condition distinct at the C seam so the
 * core effect can deliver its closed `locked` outcome instead of flattening
 * it into `io_failed`. */
static int native_sdk_secret_error_locked(const GError *error, native_sdk_credential_status_t *out_status) {
    if (!error) return 0;
    out_status->domain = g_quark_to_string(error->domain);
    out_status->code = error->code;
    if (!error->message) return 0;
    char *lower = g_ascii_strdown(error->message, -1);
    if (!lower) return 0;
    int locked = strstr(lower, "locked") != NULL;
    g_free(lower);
    return locked;
}

int native_sdk_gtk_credentials_available(native_sdk_gtk_host_t *host) {
    (void)host;
    return native_sdk_load_secret_api() ? 1 : 0;
}

int native_sdk_gtk_set_credential(native_sdk_gtk_host_t *host, const char *service, size_t service_len, const char *account, size_t account_len, const char *secret, size_t secret_len, native_sdk_credential_status_t *out_status) {
    (void)host;
    native_sdk_secret_api_t *api = native_sdk_load_secret_api();
    if (!api || !service || service_len == 0 || !account || account_len == 0 || (!secret && secret_len > 0)) return 0;

    char *service_copy = native_sdk_strndup(service, service_len);
    char *account_copy = native_sdk_strndup(account, account_len);
    gchar *encoded = g_base64_encode((const guchar *)(secret ? secret : ""), secret_len);
    char *secret_copy = encoded ? g_strdup_printf("%s%s", native_sdk_credential_bytes_prefix, encoded) : NULL;
    if (!service_copy || !account_copy || !secret_copy) {
        free(service_copy);
        free(account_copy);
        if (encoded) native_sdk_secure_gfree(encoded, strlen(encoded));
        if (secret_copy) native_sdk_secure_gfree(secret_copy, strlen(secret_copy));
        return 0;
    }

    char *label = g_strdup_printf("%s:%s", service_copy, account_copy);
    if (!label) {
        free(service_copy);
        free(account_copy);
        native_sdk_secure_gfree(encoded, strlen(encoded));
        native_sdk_secure_gfree(secret_copy, strlen(secret_copy));
        return 0;
    }

    GError *error = NULL;
    gboolean ok = api->store_sync(&native_sdk_credential_schema, "default", label, secret_copy, NULL, &error, "service", service_copy, "account", account_copy, NULL);
    int locked = native_sdk_secret_error_locked(error, out_status);
    if (error) g_error_free(error);

    g_free(label);
    free(service_copy);
    free(account_copy);
    native_sdk_secure_gfree(encoded, strlen(encoded));
    native_sdk_secure_gfree(secret_copy, strlen(secret_copy));
    return locked ? -2 : (ok ? 1 : 0);
}

size_t native_sdk_gtk_get_credential(native_sdk_gtk_host_t *host, const char *service, size_t service_len, const char *account, size_t account_len, char *buffer, size_t buffer_len, native_sdk_credential_status_t *out_status) {
    (void)host;
    native_sdk_secret_api_t *api = native_sdk_load_secret_api();
    if (!api || !service || service_len == 0 || !account || account_len == 0 || (!buffer && buffer_len > 0)) return SIZE_MAX - 1;

    char *service_copy = native_sdk_strndup(service, service_len);
    char *account_copy = native_sdk_strndup(account, account_len);
    if (!service_copy || !account_copy) {
        free(service_copy);
        free(account_copy);
        return SIZE_MAX - 1;
    }

    GError *error = NULL;
    char *password = api->lookup_sync(&native_sdk_credential_schema, NULL, &error, "service", service_copy, "account", account_copy, NULL);
    free(service_copy);
    free(account_copy);
    if (error) {
        int locked = native_sdk_secret_error_locked(error, out_status);
        g_error_free(error);
        return locked ? SIZE_MAX - 2 : SIZE_MAX - 1;
    }
    if (!password) return SIZE_MAX;

    size_t password_len = strlen(password);
    const size_t prefix_len = sizeof(native_sdk_credential_bytes_prefix) - 1;
    if (password_len >= prefix_len && memcmp(password, native_sdk_credential_bytes_prefix, prefix_len) == 0) {
        gsize decoded_len = 0;
        guchar *decoded = g_base64_decode(password + prefix_len, &decoded_len);
        if (!decoded && decoded_len != 0) {
            native_sdk_secure_gfree(password, password_len);
            return SIZE_MAX - 1;
        }
        if (decoded_len <= buffer_len && decoded_len > 0) memcpy(buffer, decoded, decoded_len);
        if (decoded) native_sdk_secure_gfree((char *)decoded, decoded_len);
        native_sdk_secure_gfree(password, password_len);
        return decoded_len;
    }
    if (password_len <= buffer_len && password_len > 0) memcpy(buffer, password, password_len);
    native_sdk_secure_gfree(password, password_len);
    return password_len;
}

int native_sdk_gtk_delete_credential(native_sdk_gtk_host_t *host, const char *service, size_t service_len, const char *account, size_t account_len, native_sdk_credential_status_t *out_status) {
    (void)host;
    native_sdk_secret_api_t *api = native_sdk_load_secret_api();
    if (!api || !service || service_len == 0 || !account || account_len == 0) return 0;

    char *service_copy = native_sdk_strndup(service, service_len);
    char *account_copy = native_sdk_strndup(account, account_len);
    if (!service_copy || !account_copy) {
        free(service_copy);
        free(account_copy);
        return 0;
    }

    GError *error = NULL;
    gboolean ok = api->clear_sync(&native_sdk_credential_schema, NULL, &error, "service", service_copy, "account", account_copy, NULL);
    free(service_copy);
    free(account_copy);
    if (error) {
        int locked = native_sdk_secret_error_locked(error, out_status);
        g_error_free(error);
        return locked ? -2 : -1;
    }
    return ok ? 1 : 0;
}

size_t native_sdk_gtk_format_local_time(native_sdk_gtk_host_t *host, int64_t timestamp_ms, int style, char *buffer, size_t buffer_len) {
    (void)host;
    if (!buffer || buffer_len == 0 || style < 0 || style > 2) return 0;
    gint64 seconds = timestamp_ms / 1000;
    if (timestamp_ms < 0 && timestamp_ms % 1000 != 0) seconds -= 1;
    GDateTime *date = g_date_time_new_from_unix_local(seconds);
    if (!date) return 0;
    const char *pattern = style == 0 ? "%x" : (style == 1 ? "%X" : "%x %X");
    char *text = g_date_time_format(date, pattern);
    g_date_time_unref(date);
    if (!text) return 0;
    size_t len = strlen(text);
    if (len == 0 || len > buffer_len) {
        g_free(text);
        return 0;
    }
    memcpy(buffer, text, len);
    g_free(text);
    return len;
}

/* ---------------------------------------------------------------- audio
 *
 * Backend: the GStreamer PLAYBIN pipeline (gst-1.0). One in-box element
 * covers the whole contract the other desktop hosts implement: local
 * MP3 decode, progressive HTTP(S) streaming (audible before the
 * download finishes, with honest buffering reports), pause/resume,
 * accurate seek, per-pipeline volume, duration, and natural-end EOS.
 * The library is runtime-loaded with dlopen exactly like libsecret
 * above, so the toolkit's build inputs and link surface stay GTK +
 * WebKitGTK only; a host without GStreamer reports the audio
 * capabilities unsupported and every call degrades to the explicit
 * unsupported answer — never a crash.
 *
 * Contract mirror of the macOS and Windows hosts: one player for the
 * whole app; URL sources resolve verified-cache-first, then stream
 * while a PARALLEL download fills the cache (part file beside the final
 * name, size-verified against the manifest, atomic same-directory
 * rename — a partial file never occupies the cache name, even across a
 * crash); LOADED is asynchronous (preroll complete), position ticks
 * ride a 500 ms GLib timer armed only while playing, completion and
 * failure are single terminal reports. Threading is simpler here than
 * on the other hosts: the bus signal watch is a GSource on the default
 * GLib main context — the same loop GTK runs — so every pipeline
 * message already arrives on the loop thread and host state stays
 * loop-thread-owned with no marshalling layer.
 *
 * The cache fill downloads over libsoup (session_send + GInputStream),
 * also dlopen-loaded: WebKitGTK links libsoup-3.0, so the library is
 * present wherever this host runs, and it handles TLS, redirects, and
 * chunked transfer that a hand-rolled socket client would have to
 * rebuild. No fill download runs when it is unavailable — the stream
 * still plays; the next play streams again. */

#define NATIVE_SDK_AUDIO_EVENT_LOADED 0
#define NATIVE_SDK_AUDIO_EVENT_POSITION 1
#define NATIVE_SDK_AUDIO_EVENT_COMPLETED 2
#define NATIVE_SDK_AUDIO_EVENT_FAILED 3
#define NATIVE_SDK_AUDIO_EVENT_SPECTRUM 4

/* 500 ms is the shared coarse position cadence (macOS, Windows, and the
 * null platform tick the same), so frame-clock scrubber interpolation
 * behaves identically across hosts. */
#define NATIVE_SDK_AUDIO_POSITION_INTERVAL_MS 500

/* Spectrum analysis contract (shared across hosts, see the SDK's audio
 * event documentation): 32 report bands with log-spaced buckets
 * covering 50 Hz..16 kHz; each byte is the bucket's PEAK magnitude in
 * dBFS clamped to [-60, 0] and mapped linearly onto 0..255. The
 * analyzer itself runs at a higher LINEAR resolution (128 bins over
 * 0..rate/2) so the log fold has real data in the low buckets, and
 * posts every 40 ms — only while samples actually flow, so pause and
 * stop starve the reports naturally. The interval is nanoseconds
 * (GStreamer clock time, hand-mirrored like the other constants). */
#define NATIVE_SDK_AUDIO_SPECTRUM_BANDS 32
#define NATIVE_SDK_AUDIO_SPECTRUM_SOURCE_BANDS 128
#define NATIVE_SDK_AUDIO_SPECTRUM_INTERVAL_NS ((guint64)40000000)
#define NATIVE_SDK_AUDIO_SPECTRUM_FLOOR_DB (-60.0f)
#define NATIVE_SDK_AUDIO_SPECTRUM_MIN_HZ 50.0f
#define NATIVE_SDK_AUDIO_SPECTRUM_MAX_HZ 16000.0f

/* GStreamer core constants, mirrored from the stable public API (the
 * same hand-mirroring the libsecret schema above uses): element states,
 * the time format, and the flushing/accurate seek flags. */
#define NATIVE_SDK_GST_STATE_NULL 1
#define NATIVE_SDK_GST_STATE_PAUSED 3
#define NATIVE_SDK_GST_STATE_PLAYING 4
#define NATIVE_SDK_GST_STATE_CHANGE_FAILURE 0
#define NATIVE_SDK_GST_STATE_CHANGE_ASYNC 2
#define NATIVE_SDK_GST_FORMAT_TIME 3
#define NATIVE_SDK_GST_SEEK_FLAG_FLUSH (1 << 0)
#define NATIVE_SDK_GST_SEEK_FLAG_ACCURATE (1 << 1)
/* playbin "flags": decode audio with software volume only — no video
 * sink is ever built (the deselected-non-audio-streams discipline the
 * other hosts apply); BUFFERING additionally emits buffering messages
 * while a stream's queue fills, the honest stall signal. */
#define NATIVE_SDK_GST_PLAY_FLAG_AUDIO (1u << 1)
#define NATIVE_SDK_GST_PLAY_FLAG_SOFT_VOLUME (1u << 4)
#define NATIVE_SDK_GST_PLAY_FLAG_BUFFERING (1u << 8)

typedef int (*native_sdk_gst_init_check_fn)(int *argc, char ***argv, GError **error);
typedef void *(*native_sdk_gst_element_factory_find_fn)(const char *factory_name);
typedef void *(*native_sdk_gst_element_factory_make_fn)(const char *factory_name, const char *name);
typedef int (*native_sdk_gst_element_set_state_fn)(void *element, int state);
typedef int (*native_sdk_gst_element_query_position_fn)(void *element, int format, int64_t *cur);
typedef int (*native_sdk_gst_element_query_duration_fn)(void *element, int format, int64_t *dur);
typedef int (*native_sdk_gst_element_seek_simple_fn)(void *element, int format, int seek_flags, int64_t seek_pos);
typedef void *(*native_sdk_gst_element_get_bus_fn)(void *element);
typedef void (*native_sdk_gst_bus_add_signal_watch_fn)(void *bus);
typedef void (*native_sdk_gst_bus_remove_signal_watch_fn)(void *bus);
typedef void (*native_sdk_gst_message_parse_buffering_fn)(void *message, int *percent);
typedef void (*native_sdk_gst_message_parse_state_changed_fn)(void *message, int *old_state, int *new_state, int *pending_state);

typedef struct native_sdk_gst_api {
    int attempted;
    int ready;
    void *handle;
    native_sdk_gst_init_check_fn init_check;
    native_sdk_gst_element_factory_find_fn element_factory_find;
    native_sdk_gst_element_factory_make_fn element_factory_make;
    native_sdk_gst_element_set_state_fn element_set_state;
    native_sdk_gst_element_query_position_fn element_query_position;
    native_sdk_gst_element_query_duration_fn element_query_duration;
    native_sdk_gst_element_seek_simple_fn element_seek_simple;
    native_sdk_gst_element_get_bus_fn element_get_bus;
    native_sdk_gst_bus_add_signal_watch_fn bus_add_signal_watch;
    native_sdk_gst_bus_remove_signal_watch_fn bus_remove_signal_watch;
    native_sdk_gst_message_parse_buffering_fn message_parse_buffering;
    native_sdk_gst_message_parse_state_changed_fn message_parse_state_changed;
} native_sdk_gst_api_t;

static native_sdk_gst_api_t native_sdk_gst_api = {0};

static native_sdk_gst_api_t *native_sdk_load_gst_api(void) {
    if (native_sdk_gst_api.attempted) return native_sdk_gst_api.ready ? &native_sdk_gst_api : NULL;
    native_sdk_gst_api.attempted = 1;

    void *handle = dlopen("libgstreamer-1.0.so.0", RTLD_NOW | RTLD_LOCAL);
    if (!handle) handle = dlopen("libgstreamer-1.0.so", RTLD_NOW | RTLD_LOCAL);
    if (!handle) return NULL;

    native_sdk_gst_api.init_check = (native_sdk_gst_init_check_fn)native_sdk_dlsym(handle, "gst_init_check");
    native_sdk_gst_api.element_factory_find = (native_sdk_gst_element_factory_find_fn)native_sdk_dlsym(handle, "gst_element_factory_find");
    native_sdk_gst_api.element_factory_make = (native_sdk_gst_element_factory_make_fn)native_sdk_dlsym(handle, "gst_element_factory_make");
    native_sdk_gst_api.element_set_state = (native_sdk_gst_element_set_state_fn)native_sdk_dlsym(handle, "gst_element_set_state");
    native_sdk_gst_api.element_query_position = (native_sdk_gst_element_query_position_fn)native_sdk_dlsym(handle, "gst_element_query_position");
    native_sdk_gst_api.element_query_duration = (native_sdk_gst_element_query_duration_fn)native_sdk_dlsym(handle, "gst_element_query_duration");
    native_sdk_gst_api.element_seek_simple = (native_sdk_gst_element_seek_simple_fn)native_sdk_dlsym(handle, "gst_element_seek_simple");
    native_sdk_gst_api.element_get_bus = (native_sdk_gst_element_get_bus_fn)native_sdk_dlsym(handle, "gst_element_get_bus");
    native_sdk_gst_api.bus_add_signal_watch = (native_sdk_gst_bus_add_signal_watch_fn)native_sdk_dlsym(handle, "gst_bus_add_signal_watch");
    native_sdk_gst_api.bus_remove_signal_watch = (native_sdk_gst_bus_remove_signal_watch_fn)native_sdk_dlsym(handle, "gst_bus_remove_signal_watch");
    native_sdk_gst_api.message_parse_buffering = (native_sdk_gst_message_parse_buffering_fn)native_sdk_dlsym(handle, "gst_message_parse_buffering");
    native_sdk_gst_api.message_parse_state_changed = (native_sdk_gst_message_parse_state_changed_fn)native_sdk_dlsym(handle, "gst_message_parse_state_changed");
    const int resolved = native_sdk_gst_api.init_check && native_sdk_gst_api.element_factory_find &&
        native_sdk_gst_api.element_factory_make &&
        native_sdk_gst_api.element_set_state && native_sdk_gst_api.element_query_position &&
        native_sdk_gst_api.element_query_duration && native_sdk_gst_api.element_seek_simple &&
        native_sdk_gst_api.element_get_bus && native_sdk_gst_api.bus_add_signal_watch &&
        native_sdk_gst_api.bus_remove_signal_watch && native_sdk_gst_api.message_parse_buffering &&
        native_sdk_gst_api.message_parse_state_changed;
    if (!resolved) {
        dlclose(handle);
        memset(&native_sdk_gst_api, 0, sizeof(native_sdk_gst_api));
        native_sdk_gst_api.attempted = 1;
        return NULL;
    }
    /* One-time library bring-up (registry scan). A failed init leaves
     * the handle open — the library may hold global state by now — and
     * simply reports the backend unavailable. */
    if (!native_sdk_gst_api.init_check(NULL, NULL, NULL)) return NULL;
    /* The library alone is not a player: playbin ships in the base
     * plugin set, which distros package separately (the core library is
     * even a transitive WebKitGTK dependency, so it is nearly always
     * present). Probe the actual runtime variable — a host whose plugin
     * set cannot build a playbin answers unsupported up front instead of
     * failing every load. */
    void *playbin_factory = native_sdk_gst_api.element_factory_find("playbin");
    if (!playbin_factory) return NULL;
    g_object_unref(playbin_factory);
    native_sdk_gst_api.handle = handle;
    native_sdk_gst_api.ready = 1;
    return &native_sdk_gst_api;
}

/* The spectrum-only slice of the GStreamer surface, resolved SEPARATELY
 * from the core player symbols on purpose: these are needed only to
 * parse the `spectrum` element's bus messages and read the negotiated
 * sample rate, so a host where any of them is missing keeps a fully
 * working player and merely reports analysis unavailable — the additive
 * capability degrades alone, never the playback it rides on. GLib and
 * GObject calls (g_object_set, g_value_get_float) stay direct links,
 * as everywhere else in this file; only GStreamer goes through dlsym
 * because the toolkit's link surface is GTK + WebKitGTK. */
typedef const void *(*native_sdk_gst_message_get_structure_fn)(void *message);
typedef const char *(*native_sdk_gst_structure_get_name_fn)(const void *structure);
typedef const GValue *(*native_sdk_gst_structure_get_value_fn)(const void *structure, const char *fieldname);
typedef unsigned (*native_sdk_gst_value_list_get_size_fn)(const GValue *value);
typedef const GValue *(*native_sdk_gst_value_list_get_value_fn)(const GValue *value, unsigned index);
typedef void *(*native_sdk_gst_element_get_static_pad_fn)(void *element, const char *name);
typedef void *(*native_sdk_gst_pad_get_current_caps_fn)(void *pad);
typedef void *(*native_sdk_gst_caps_get_structure_fn)(void *caps, unsigned index);
typedef int (*native_sdk_gst_structure_get_int_fn)(const void *structure, const char *fieldname, int *value);
typedef void (*native_sdk_gst_mini_object_unref_fn)(void *mini_object);

typedef struct native_sdk_gst_spectrum_api {
    int attempted;
    int ready;
    native_sdk_gst_message_get_structure_fn message_get_structure;
    native_sdk_gst_structure_get_name_fn structure_get_name;
    native_sdk_gst_structure_get_value_fn structure_get_value;
    native_sdk_gst_value_list_get_size_fn value_list_get_size;
    native_sdk_gst_value_list_get_value_fn value_list_get_value;
    native_sdk_gst_element_get_static_pad_fn element_get_static_pad;
    native_sdk_gst_pad_get_current_caps_fn pad_get_current_caps;
    native_sdk_gst_caps_get_structure_fn caps_get_structure;
    native_sdk_gst_structure_get_int_fn structure_get_int;
    /* GstCaps is a GstMiniObject, not a GObject — its release goes
     * through gst_mini_object_unref (the header-only gst_caps_unref is
     * an inline over exactly this call). */
    native_sdk_gst_mini_object_unref_fn mini_object_unref;
} native_sdk_gst_spectrum_api_t;

static native_sdk_gst_spectrum_api_t native_sdk_gst_spectrum_api = {0};

static native_sdk_gst_spectrum_api_t *native_sdk_load_gst_spectrum_api(void) {
    if (native_sdk_gst_spectrum_api.attempted) return native_sdk_gst_spectrum_api.ready ? &native_sdk_gst_spectrum_api : NULL;
    /* Rides the core loader's handle: without a playable backend there
     * is nothing to analyze. */
    native_sdk_gst_api_t *gst = native_sdk_load_gst_api();
    native_sdk_gst_spectrum_api.attempted = 1;
    if (!gst) return NULL;
    void *handle = gst->handle;
    native_sdk_gst_spectrum_api.message_get_structure = (native_sdk_gst_message_get_structure_fn)native_sdk_dlsym(handle, "gst_message_get_structure");
    native_sdk_gst_spectrum_api.structure_get_name = (native_sdk_gst_structure_get_name_fn)native_sdk_dlsym(handle, "gst_structure_get_name");
    native_sdk_gst_spectrum_api.structure_get_value = (native_sdk_gst_structure_get_value_fn)native_sdk_dlsym(handle, "gst_structure_get_value");
    native_sdk_gst_spectrum_api.value_list_get_size = (native_sdk_gst_value_list_get_size_fn)native_sdk_dlsym(handle, "gst_value_list_get_size");
    native_sdk_gst_spectrum_api.value_list_get_value = (native_sdk_gst_value_list_get_value_fn)native_sdk_dlsym(handle, "gst_value_list_get_value");
    native_sdk_gst_spectrum_api.element_get_static_pad = (native_sdk_gst_element_get_static_pad_fn)native_sdk_dlsym(handle, "gst_element_get_static_pad");
    native_sdk_gst_spectrum_api.pad_get_current_caps = (native_sdk_gst_pad_get_current_caps_fn)native_sdk_dlsym(handle, "gst_pad_get_current_caps");
    native_sdk_gst_spectrum_api.caps_get_structure = (native_sdk_gst_caps_get_structure_fn)native_sdk_dlsym(handle, "gst_caps_get_structure");
    native_sdk_gst_spectrum_api.structure_get_int = (native_sdk_gst_structure_get_int_fn)native_sdk_dlsym(handle, "gst_structure_get_int");
    native_sdk_gst_spectrum_api.mini_object_unref = (native_sdk_gst_mini_object_unref_fn)native_sdk_dlsym(handle, "gst_mini_object_unref");
    const int resolved = native_sdk_gst_spectrum_api.message_get_structure &&
        native_sdk_gst_spectrum_api.structure_get_name && native_sdk_gst_spectrum_api.structure_get_value &&
        native_sdk_gst_spectrum_api.value_list_get_size && native_sdk_gst_spectrum_api.value_list_get_value &&
        native_sdk_gst_spectrum_api.element_get_static_pad && native_sdk_gst_spectrum_api.pad_get_current_caps &&
        native_sdk_gst_spectrum_api.caps_get_structure && native_sdk_gst_spectrum_api.structure_get_int &&
        native_sdk_gst_spectrum_api.mini_object_unref;
    if (!resolved) {
        /* The handle belongs to the core api — never closed here. */
        memset(&native_sdk_gst_spectrum_api, 0, sizeof(native_sdk_gst_spectrum_api));
        native_sdk_gst_spectrum_api.attempted = 1;
        return NULL;
    }
    native_sdk_gst_spectrum_api.ready = 1;
    return &native_sdk_gst_spectrum_api;
}

typedef void *(*native_sdk_soup_session_new_fn)(void);
typedef void *(*native_sdk_soup_message_new_fn)(const char *method, const char *uri_string);
typedef void *(*native_sdk_soup_session_send_fn)(void *session, void *message, GCancellable *cancellable, GError **error);
typedef unsigned (*native_sdk_soup_message_get_status_fn)(void *message);

typedef struct native_sdk_soup_api {
    int attempted;
    void *handle;
    native_sdk_soup_session_new_fn session_new;
    native_sdk_soup_message_new_fn message_new;
    native_sdk_soup_session_send_fn session_send;
    native_sdk_soup_message_get_status_fn message_get_status;
} native_sdk_soup_api_t;

static native_sdk_soup_api_t native_sdk_soup_api = {0};

static native_sdk_soup_api_t *native_sdk_load_soup_api(void) {
    if (native_sdk_soup_api.attempted) return native_sdk_soup_api.handle ? &native_sdk_soup_api : NULL;
    native_sdk_soup_api.attempted = 1;

    void *handle = dlopen("libsoup-3.0.so.0", RTLD_NOW | RTLD_LOCAL);
    if (!handle) handle = dlopen("libsoup-3.0.so", RTLD_NOW | RTLD_LOCAL);
    if (!handle) return NULL;

    native_sdk_soup_api.session_new = (native_sdk_soup_session_new_fn)native_sdk_dlsym(handle, "soup_session_new");
    native_sdk_soup_api.message_new = (native_sdk_soup_message_new_fn)native_sdk_dlsym(handle, "soup_message_new");
    native_sdk_soup_api.session_send = (native_sdk_soup_session_send_fn)native_sdk_dlsym(handle, "soup_session_send");
    native_sdk_soup_api.message_get_status = (native_sdk_soup_message_get_status_fn)native_sdk_dlsym(handle, "soup_message_get_status");
    if (!native_sdk_soup_api.session_new || !native_sdk_soup_api.message_new || !native_sdk_soup_api.session_send || !native_sdk_soup_api.message_get_status) {
        dlclose(handle);
        memset(&native_sdk_soup_api, 0, sizeof(native_sdk_soup_api));
        native_sdk_soup_api.attempted = 1;
        return NULL;
    }
    native_sdk_soup_api.handle = handle;
    return &native_sdk_soup_api;
}

/* The cache fill is a PARALLEL download, not a tee off the pipeline's
 * own network source: a partially buffered stream must never masquerade
 * as a cache entry. One extra request on a track's first (uncached)
 * play buys a stock streaming path and a cache whose entries are whole
 * files by construction: downloaded beside the final name,
 * size-verified against the manifest, and renamed into place — a
 * same-directory rename, so a partial file never occupies the cache
 * name even across a crash. Detached GLib thread, file and network work
 * only, never host state; a failed or cancelled download simply leaves
 * no cache entry (the next play streams again). */
typedef struct native_sdk_audio_download {
    char *url;
    char *cache_path;
    uint64_t expected_bytes;
    GCancellable *cancel; /* the job owns one reference */
} native_sdk_audio_download_t;

static gpointer native_sdk_audio_download_thread(gpointer data) {
    native_sdk_audio_download_t *job = data;
    native_sdk_soup_api_t *soup = native_sdk_load_soup_api();
    char *part_path = g_strdup_printf("%s.part", job->cache_path);
    int ok = 0;
    if (soup && part_path) {
        char *directory = g_path_get_dirname(job->cache_path);
        if (directory) {
            g_mkdir_with_parents(directory, 0700);
            g_free(directory);
        }
        g_remove(part_path);
        void *session = soup->session_new();
        void *message = session ? soup->message_new("GET", job->url) : NULL;
        GInputStream *stream = message ? (GInputStream *)soup->session_send(session, message, job->cancel, NULL) : NULL;
        FILE *file = NULL;
        /* Only a 200 installs bytes — an error page must never
         * masquerade as a track. */
        if (stream && soup->message_get_status(message) == 200) file = g_fopen(part_path, "wb");
        if (file) {
            char buffer[64 * 1024];
            for (;;) {
                gssize count = g_input_stream_read(stream, buffer, sizeof(buffer), job->cancel, NULL);
                if (count < 0) break; /* network error or cancelled */
                if (count == 0) {
                    ok = 1;
                    break;
                }
                if (fwrite(buffer, 1, (size_t)count, file) != (size_t)count) break;
            }
            if (fclose(file) != 0) ok = 0;
        }
        if (stream) {
            g_input_stream_close(stream, NULL, NULL);
            g_object_unref(stream);
        }
        if (message) g_object_unref(message);
        if (session) g_object_unref(session);
    }
    if (ok && part_path && !g_cancellable_is_cancelled(job->cancel)) {
        GStatBuf stat_buf;
        /* Truncated or wrong content: never installed. */
        ok = g_stat(part_path, &stat_buf) == 0 &&
            (job->expected_bytes == 0 || (uint64_t)stat_buf.st_size == job->expected_bytes);
        if (ok) {
            g_remove(job->cache_path);
            ok = g_rename(part_path, job->cache_path) == 0;
        }
    } else {
        ok = 0;
    }
    if (!ok && part_path) g_remove(part_path);
    g_free(part_path);
    free(job->url);
    free(job->cache_path);
    g_object_unref(job->cancel);
    free(job);
    return NULL;
}

static void native_sdk_audio_emit_report(native_sdk_gtk_host_t *host, int kind, uint64_t position_ms, uint64_t duration_ms, int playing, int buffering) {
    native_sdk_emit(host, (native_sdk_gtk_event_t){
        .kind = NATIVE_SDK_GTK_EVENT_AUDIO,
        .timestamp_ns = native_sdk_gpu_timestamp_ns(),
        .audio_kind = kind,
        .audio_position_ms = position_ms,
        .audio_duration_ms = duration_ms,
        .audio_playing = playing,
        .audio_buffering = buffering,
    });
}

/* Live position off the pipeline clock; unanswerable (pre-preroll) reads
 * report 0. Nanoseconds to ms. */
static uint64_t native_sdk_audio_position_ms(native_sdk_gtk_host_t *host) {
    native_sdk_gst_api_t *gst = native_sdk_load_gst_api();
    if (!gst || !host->audio.playbin) return 0;
    int64_t position = 0;
    if (!gst->element_query_position(host->audio.playbin, NATIVE_SDK_GST_FORMAT_TIME, &position) || position < 0) return 0;
    return (uint64_t)position / 1000000ull;
}

static void native_sdk_audio_emit_event(native_sdk_gtk_host_t *host, int kind) {
    native_sdk_gtk_audio_t *audio = &host->audio;
    native_sdk_audio_emit_report(host, kind, native_sdk_audio_position_ms(host), audio->duration_ms, audio->playing ? 1 : 0, audio->buffering ? 1 : 0);
}

/* The SPECTRUM sibling of the report emit above: the transport readout
 * fills exactly like a position tick's (live position at emit time)
 * with the folded band bytes on top. Every other emit in this section
 * zero-initializes the event struct, so audio_bands is all zeros on
 * every non-spectrum event by construction.
 *
 * No occluded/minimized emission gate here, DELIBERATELY — the same
 * reasoning as the frame emission's missing occlusion throttle: GTK4
 * offers no visibility fact that holds across backends (full coverage
 * is unreported, Wayland keeps minimize compositor-private, and the
 * toplevel "suspended" state is compositor-dependent and can arrive
 * late or never), and gating on a signal that may never clear would
 * freeze visible bars on some desktops — worse than the CPU the gate
 * saves. The macOS host parks its spectrum tick while no window is
 * visible and the Windows host drops emission while every window is
 * minimized; if a dependable cross-backend visibility fact lands in
 * the toolkit's GTK floor, gate here exactly like them: no events
 * while hidden, next report immediately on reveal. */
static void native_sdk_audio_emit_spectrum(native_sdk_gtk_host_t *host, const uint8_t bands[NATIVE_SDK_AUDIO_SPECTRUM_BANDS]) {
    native_sdk_gtk_audio_t *audio = &host->audio;
    native_sdk_gtk_event_t event = {
        .kind = NATIVE_SDK_GTK_EVENT_AUDIO,
        .timestamp_ns = native_sdk_gpu_timestamp_ns(),
        .audio_kind = NATIVE_SDK_AUDIO_EVENT_SPECTRUM,
        .audio_position_ms = native_sdk_audio_position_ms(host),
        .audio_duration_ms = audio->duration_ms,
        .audio_playing = audio->playing ? 1 : 0,
        .audio_buffering = audio->buffering ? 1 : 0,
    };
    memcpy(event.audio_bands, bands, sizeof(event.audio_bands));
    native_sdk_emit(host, event);
}

/* WM-timer analog for the audio position tick: one position report per
 * interval while a playback is live; a straggler after teardown retires
 * itself. Streams may learn their real duration late — re-query while
 * it is still unknown so the tick's readout converges on the truth. */
static gboolean native_sdk_audio_position_tick(gpointer data) {
    native_sdk_gtk_host_t *host = data;
    native_sdk_gtk_audio_t *audio = &host->audio;
    if (!audio->active) {
        audio->position_timer = 0;
        return G_SOURCE_REMOVE;
    }
    if (audio->duration_ms == 0) {
        native_sdk_gst_api_t *gst = native_sdk_load_gst_api();
        int64_t duration = 0;
        if (gst && audio->playbin && gst->element_query_duration(audio->playbin, NATIVE_SDK_GST_FORMAT_TIME, &duration) && duration > 0) {
            audio->duration_ms = (uint64_t)duration / 1000000ull;
        }
    }
    native_sdk_audio_emit_event(host, NATIVE_SDK_AUDIO_EVENT_POSITION);
    return G_SOURCE_CONTINUE;
}

static void native_sdk_audio_stop_position_timer(native_sdk_gtk_host_t *host) {
    if (host->audio.position_timer) {
        g_source_remove(host->audio.position_timer);
        host->audio.position_timer = 0;
    }
}

static void native_sdk_audio_start_position_timer(native_sdk_gtk_host_t *host) {
    if (host->audio.position_timer) return;
    host->audio.position_timer = g_timeout_add(NATIVE_SDK_AUDIO_POSITION_INTERVAL_MS, native_sdk_audio_position_tick, host);
}

/* Release the whole pipeline. The bus watch comes off first, so no
 * message outlives the player it belonged to. The cache download is
 * cancelled when the caller says so (replacement, explicit stop,
 * failure — a skipped track should not keep burning bandwidth) but
 * ORPHANED on natural completion: it is usually already done, and
 * letting a straggler finish installs the cache entry the completed
 * play earned. */
static void native_sdk_audio_release(native_sdk_gtk_host_t *host, int cancel_download) {
    native_sdk_gtk_audio_t *audio = &host->audio;
    native_sdk_gst_api_t *gst = native_sdk_load_gst_api();
    native_sdk_audio_stop_position_timer(host);
    if (audio->bus) {
        for (size_t i = 0; i < G_N_ELEMENTS(audio->bus_handlers); i++) {
            if (audio->bus_handlers[i]) g_signal_handler_disconnect(audio->bus, audio->bus_handlers[i]);
            audio->bus_handlers[i] = 0;
        }
        if (gst) gst->bus_remove_signal_watch(audio->bus);
        g_object_unref(audio->bus);
        audio->bus = NULL;
    }
    if (audio->playbin) {
        if (gst) gst->element_set_state(audio->playbin, NATIVE_SDK_GST_STATE_NULL);
        g_object_unref(audio->playbin);
        audio->playbin = NULL;
    }
    if (audio->spectrum) {
        /* The playbin owned the analyzer's pipeline membership and is
         * already released; this drops the one ref sunk at attach. */
        g_object_unref(audio->spectrum);
        audio->spectrum = NULL;
    }
    if (audio->download_cancel) {
        if (cancel_download) g_cancellable_cancel(audio->download_cancel);
        g_object_unref(audio->download_cancel);
        audio->download_cancel = NULL;
    }
    free(audio->cache_entry_path);
    memset(audio, 0, sizeof(*audio));
    audio->volume = 1.0;
}

/* Bus signal handlers. All of these run on the GLib main loop (the bus
 * signal watch is a main-context GSource), so they touch host state
 * directly — the loop-thread-ownership rule the other hosts enforce
 * with an explicit marshalling hop holds here by construction. */

/* Preroll complete: the pipeline knows its duration and accepts
 * transport calls. Apply the queued intent (seek, play), THEN
 * acknowledge with LOADED so the event carries the honest playing flag
 * — the runtime issues play immediately after load, before readiness,
 * exactly like the other hosts. Later async-done messages (each
 * flushing seek produces one) change nothing here. */
static void native_sdk_audio_on_async_done(void *bus, void *message, gpointer data) {
    (void)bus;
    (void)message;
    native_sdk_gtk_host_t *host = data;
    native_sdk_gtk_audio_t *audio = &host->audio;
    native_sdk_gst_api_t *gst = native_sdk_load_gst_api();
    if (!gst || !audio->active || !audio->playbin || audio->ready) return;
    audio->ready = 1;
    int64_t duration = 0;
    if (gst->element_query_duration(audio->playbin, NATIVE_SDK_GST_FORMAT_TIME, &duration) && duration > 0) {
        audio->duration_ms = (uint64_t)duration / 1000000ull;
    }
    if (audio->has_pending_seek) {
        audio->has_pending_seek = 0;
        gst->element_seek_simple(audio->playbin, NATIVE_SDK_GST_FORMAT_TIME, NATIVE_SDK_GST_SEEK_FLAG_FLUSH | NATIVE_SDK_GST_SEEK_FLAG_ACCURATE, (int64_t)audio->pending_seek_ms * 1000000);
    }
    if (audio->pending_play) {
        audio->pending_play = 0;
        if (!audio->refilling) gst->element_set_state(audio->playbin, NATIVE_SDK_GST_STATE_PLAYING);
    }
    if (!audio->loaded_emitted) {
        audio->loaded_emitted = 1;
        native_sdk_audio_emit_event(host, NATIVE_SDK_AUDIO_EVENT_LOADED);
    }
}

/* The pipeline actually reached PLAYING: a fresh stream's optimistic
 * buffering flag drops here and is emitted immediately (not at the next
 * tick), the same transition report the other hosts make when their
 * transport starts rolling. */
static void native_sdk_audio_on_state_changed(void *bus, void *message, gpointer data) {
    (void)bus;
    native_sdk_gtk_host_t *host = data;
    native_sdk_gtk_audio_t *audio = &host->audio;
    native_sdk_gst_api_t *gst = native_sdk_load_gst_api();
    if (!gst || !audio->active || !audio->buffering || audio->refilling) return;
    int old_state = 0;
    int new_state = 0;
    int pending_state = 0;
    gst->message_parse_state_changed(message, &old_state, &new_state, &pending_state);
    if (new_state != NATIVE_SDK_GST_STATE_PLAYING) return;
    audio->buffering = 0;
    native_sdk_audio_emit_event(host, NATIVE_SDK_AUDIO_EVENT_POSITION);
}

/* The sample rate the analyzer negotiated, read from its sink pad's
 * current caps: the spectrum element reports linear bins over
 * 0..rate/2, so the fold needs the real rate to place bin centers on
 * the frequency axis. Cached once learned (one pipeline analyzes one
 * track, the rate never changes mid-stream); until caps exist the
 * fold assumes 48 kHz WITHOUT caching, so a later message can still
 * learn the truth. */
static int native_sdk_audio_spectrum_rate(native_sdk_gtk_host_t *host) {
    native_sdk_gtk_audio_t *audio = &host->audio;
    if (audio->spectrum_rate > 0) return audio->spectrum_rate;
    native_sdk_gst_spectrum_api_t *api = native_sdk_load_gst_spectrum_api();
    int rate = 0;
    void *pad = api ? api->element_get_static_pad(audio->spectrum, "sink") : NULL;
    if (pad) {
        void *caps = api->pad_get_current_caps(pad);
        if (caps) {
            const void *structure = api->caps_get_structure(caps, 0);
            if (!structure || !api->structure_get_int(structure, "rate", &rate)) rate = 0;
            api->mini_object_unref(caps);
        }
        g_object_unref(pad);
    }
    if (rate > 0) {
        audio->spectrum_rate = rate;
        return rate;
    }
    return 48000;
}

/* ELEMENT bus messages: the analyzer posts one GstStructure named
 * "spectrum" per interval — but only while samples flow through it, so
 * pause, stop, and a buffering stall end the reports without any
 * bookkeeping here. The "magnitude" field is a GValue LIST of floats,
 * one dB magnitude per linear bin over 0..rate/2; the fold below maps
 * each bin center onto the 32 log-spaced 50 Hz..16 kHz report buckets
 * and keeps the bucket PEAK. Low buckets narrower than one linear bin
 * borrow the bin that covers their center frequency, so the bass bars
 * read the real (coarser) magnitude instead of resting at the floor. */
static void native_sdk_audio_on_element(void *bus, void *message, gpointer data) {
    (void)bus;
    native_sdk_gtk_host_t *host = data;
    native_sdk_gtk_audio_t *audio = &host->audio;
    native_sdk_gst_spectrum_api_t *api = native_sdk_load_gst_spectrum_api();
    if (!api || !audio->active || !audio->spectrum) return;
    const void *structure = api->message_get_structure(message);
    if (!structure) return;
    const char *name = api->structure_get_name(structure);
    if (!name || strcmp(name, "spectrum") != 0) return;
    const GValue *magnitudes = api->structure_get_value(structure, "magnitude");
    if (!magnitudes) return;
    const unsigned bins = api->value_list_get_size(magnitudes);
    if (bins == 0) return;

    const int rate = native_sdk_audio_spectrum_rate(host);
    const float bin_hz = ((float)rate * 0.5f) / (float)bins;
    if (bin_hz <= 0.0f) return;
    /* Log-spaced bucket edges: edge(k) = 50 Hz * (16000/50)^(k/32). */
    const float span = logf(NATIVE_SDK_AUDIO_SPECTRUM_MAX_HZ / NATIVE_SDK_AUDIO_SPECTRUM_MIN_HZ);

    float peak_db[NATIVE_SDK_AUDIO_SPECTRUM_BANDS];
    int filled[NATIVE_SDK_AUDIO_SPECTRUM_BANDS] = {0};
    for (int k = 0; k < NATIVE_SDK_AUDIO_SPECTRUM_BANDS; k++) peak_db[k] = NATIVE_SDK_AUDIO_SPECTRUM_FLOOR_DB;
    for (unsigned i = 0; i < bins; i++) {
        const float center = ((float)i + 0.5f) * bin_hz;
        if (center < NATIVE_SDK_AUDIO_SPECTRUM_MIN_HZ || center >= NATIVE_SDK_AUDIO_SPECTRUM_MAX_HZ) continue;
        int bucket = (int)((float)NATIVE_SDK_AUDIO_SPECTRUM_BANDS * logf(center / NATIVE_SDK_AUDIO_SPECTRUM_MIN_HZ) / span);
        if (bucket < 0) bucket = 0;
        if (bucket >= NATIVE_SDK_AUDIO_SPECTRUM_BANDS) bucket = NATIVE_SDK_AUDIO_SPECTRUM_BANDS - 1;
        const GValue *value = api->value_list_get_value(magnitudes, i);
        if (!value) continue;
        const float magnitude = g_value_get_float(value);
        if (!filled[bucket] || magnitude > peak_db[bucket]) {
            peak_db[bucket] = magnitude;
            filled[bucket] = 1;
        }
    }
    for (int k = 0; k < NATIVE_SDK_AUDIO_SPECTRUM_BANDS; k++) {
        if (filled[k]) continue;
        /* No bin center landed in this bucket (it is narrower than one
         * linear bin): read the bin covering the bucket's geometric
         * center instead. */
        const float lo = NATIVE_SDK_AUDIO_SPECTRUM_MIN_HZ * expf(span * (float)k / (float)NATIVE_SDK_AUDIO_SPECTRUM_BANDS);
        const float hi = NATIVE_SDK_AUDIO_SPECTRUM_MIN_HZ * expf(span * (float)(k + 1) / (float)NATIVE_SDK_AUDIO_SPECTRUM_BANDS);
        const unsigned bin = (unsigned)(sqrtf(lo * hi) / bin_hz);
        if (bin >= bins) continue;
        const GValue *value = api->value_list_get_value(magnitudes, bin);
        if (value) peak_db[k] = g_value_get_float(value);
    }

    uint8_t bands[NATIVE_SDK_AUDIO_SPECTRUM_BANDS];
    for (int k = 0; k < NATIVE_SDK_AUDIO_SPECTRUM_BANDS; k++) {
        float magnitude = peak_db[k];
        if (magnitude < NATIVE_SDK_AUDIO_SPECTRUM_FLOOR_DB) magnitude = NATIVE_SDK_AUDIO_SPECTRUM_FLOOR_DB;
        if (magnitude > 0.0f) magnitude = 0.0f;
        bands[k] = (uint8_t)((magnitude - NATIVE_SDK_AUDIO_SPECTRUM_FLOOR_DB) * (255.0f / -NATIVE_SDK_AUDIO_SPECTRUM_FLOOR_DB) + 0.5f);
    }
    native_sdk_audio_emit_spectrum(host, bands);
}

/* Stream buffering reports. Below 100% the queue is refilling: hold the
 * pipeline paused internally (transport intent unchanged — the events
 * keep saying playing+buffering, the honest stall shape) until the
 * 100% report resumes it. */
static void native_sdk_audio_on_buffering(void *bus, void *message, gpointer data) {
    (void)bus;
    native_sdk_gtk_host_t *host = data;
    native_sdk_gtk_audio_t *audio = &host->audio;
    native_sdk_gst_api_t *gst = native_sdk_load_gst_api();
    if (!gst || !audio->active || !audio->playbin) return;
    int percent = 0;
    gst->message_parse_buffering(message, &percent);
    if (percent < 100) {
        audio->refilling = 1;
        if (!audio->buffering) {
            audio->buffering = 1;
            native_sdk_audio_emit_event(host, NATIVE_SDK_AUDIO_EVENT_POSITION);
        }
        if (audio->playing && audio->ready) gst->element_set_state(audio->playbin, NATIVE_SDK_GST_STATE_PAUSED);
    } else {
        audio->refilling = 0;
        if (audio->playing && audio->ready) {
            /* The flag normally drops at the PLAYING state-changed
             * message. But when the refill resolved before the earlier
             * PAUSED request ever completed, the pipeline never left
             * PLAYING, this set_state is a no-op, and no transition
             * message will ever fire — the flag would ride every
             * position tick for the rest of the track. GStreamer
             * reports exactly that case through the set_state result:
             * anything other than ASYNC means no transition is in
             * flight (the pipeline is at the target state now, or the
             * error path owns it), so no message is coming and the
             * flag drops here. ASYNC means a real transition is
             * rolling and the state-changed handler keeps ownership of
             * the drop, emitted the moment PLAYING is actually
             * reached. */
            const int change = gst->element_set_state(audio->playbin, NATIVE_SDK_GST_STATE_PLAYING);
            if (change != NATIVE_SDK_GST_STATE_CHANGE_ASYNC &&
                change != NATIVE_SDK_GST_STATE_CHANGE_FAILURE &&
                audio->buffering) {
                audio->buffering = 0;
                native_sdk_audio_emit_event(host, NATIVE_SDK_AUDIO_EVENT_POSITION);
            }
        } else if (audio->buffering && !audio->playing) {
            audio->buffering = 0;
            native_sdk_audio_emit_event(host, NATIVE_SDK_AUDIO_EVENT_POSITION);
        }
    }
}

/* Natural end of the track. Retire-before-emit discipline (mirroring
 * the other hosts): the completion Msg routinely starts the NEXT track
 * from inside its own dispatch, and tearing down afterwards would
 * destroy the player that load just installed. The duration is captured
 * first so the event carries the honest terminal position. The cache
 * download is orphaned, not cancelled — completion is what earned the
 * cache entry. */
static void native_sdk_audio_on_eos(void *bus, void *message, gpointer data) {
    (void)bus;
    (void)message;
    native_sdk_gtk_host_t *host = data;
    if (!host->audio.active) return;
    const uint64_t duration_ms = host->audio.duration_ms;
    native_sdk_audio_release(host, 0);
    native_sdk_audio_emit_report(host, NATIVE_SDK_AUDIO_EVENT_COMPLETED, duration_ms, duration_ms, 0, 0);
}

/* A load that never became playable or a pipeline that died mid-flight:
 * one FAILED report, player retired first. The cache download dies too
 * — bytes from a failing source are not trustworthy — and a verified
 * cache entry that failed to play is corrupt: deleted here so it never
 * fools the next lookup (that play streams and refills). */
static void native_sdk_audio_on_error(void *bus, void *message, gpointer data) {
    (void)bus;
    (void)message;
    native_sdk_gtk_host_t *host = data;
    if (!host->audio.active) return;
    if (host->audio.cache_entry_path) g_remove(host->audio.cache_entry_path);
    native_sdk_audio_release(host, 1);
    native_sdk_audio_emit_report(host, NATIVE_SDK_AUDIO_EVENT_FAILED, 0, 0, 0, 0);
}

/* Build one playbin around a URI, arm the bus watch, and start the
 * asynchronous preroll (LOADED follows at async-done). */
static int native_sdk_audio_attach(native_sdk_gtk_host_t *host, const char *uri, int streaming) {
    native_sdk_gst_api_t *gst = native_sdk_load_gst_api();
    if (!gst) return 0;
    native_sdk_gtk_audio_t *audio = &host->audio;
    void *playbin = gst->element_factory_make("playbin", "native-sdk-audio");
    if (!playbin) return 0;
    unsigned int flags = NATIVE_SDK_GST_PLAY_FLAG_AUDIO | NATIVE_SDK_GST_PLAY_FLAG_SOFT_VOLUME;
    if (streaming) flags |= NATIVE_SDK_GST_PLAY_FLAG_BUFFERING;
    g_object_set(playbin, "uri", uri, "flags", flags, "volume", audio->volume, NULL);
    /* Spectrum analysis, strictly additive: a `spectrum` element
     * (gst-plugins-good) installed as the playbin's audio-filter, so
     * the analyzer sees exactly the samples this app plays — never a
     * capture of the system mix. Built only when the spectrum-only
     * symbol slice AND the element factory resolve; on any miss the
     * playbin plays exactly as before and SPECTRUM reports simply
     * never flow. Configured for the shared contract: a higher LINEAR
     * bin count for the log fold, one message per 40 ms, the -60 dB
     * analysis floor, magnitudes only (phase is never read). */
    if (native_sdk_load_gst_spectrum_api()) {
        void *analyzer = gst->element_factory_make("spectrum", "native-sdk-audio-spectrum");
        if (analyzer) {
            /* A fresh element is floating; sinking one ref here keeps
             * the analyzer alive for rate queries until release even
             * if the playbin drops its own. */
            g_object_ref_sink(analyzer);
            g_object_set(analyzer,
                "bands", (guint)NATIVE_SDK_AUDIO_SPECTRUM_SOURCE_BANDS,
                "interval", NATIVE_SDK_AUDIO_SPECTRUM_INTERVAL_NS,
                "threshold", (gint)NATIVE_SDK_AUDIO_SPECTRUM_FLOOR_DB,
                "post-messages", (gboolean)TRUE,
                "message-magnitude", (gboolean)TRUE,
                "message-phase", (gboolean)FALSE,
                NULL);
            g_object_set(playbin, "audio-filter", analyzer, NULL);
            audio->spectrum = analyzer;
        }
    }
    void *bus = gst->element_get_bus(playbin);
    if (!bus) {
        g_object_unref(playbin);
        return 0;
    }
    gst->bus_add_signal_watch(bus);
    audio->bus_handlers[0] = g_signal_connect(bus, "message::eos", G_CALLBACK(native_sdk_audio_on_eos), host);
    audio->bus_handlers[1] = g_signal_connect(bus, "message::error", G_CALLBACK(native_sdk_audio_on_error), host);
    audio->bus_handlers[2] = g_signal_connect(bus, "message::buffering", G_CALLBACK(native_sdk_audio_on_buffering), host);
    audio->bus_handlers[3] = g_signal_connect(bus, "message::async-done", G_CALLBACK(native_sdk_audio_on_async_done), host);
    audio->bus_handlers[4] = g_signal_connect(bus, "message::state-changed", G_CALLBACK(native_sdk_audio_on_state_changed), host);
    if (audio->spectrum) audio->bus_handlers[5] = g_signal_connect(bus, "message::element", G_CALLBACK(native_sdk_audio_on_element), host);
    audio->playbin = playbin;
    audio->bus = bus;
    if (gst->element_set_state(playbin, NATIVE_SDK_GST_STATE_PAUSED) == NATIVE_SDK_GST_STATE_CHANGE_FAILURE) {
        native_sdk_audio_release(host, 0);
        return 0;
    }
    return 1;
}

/* Synchronous local-file load: 0 loading (the asynchronous LOADED
 * acknowledgment follows at preroll), 1 missing file, 2 unusable, 3 no
 * backend — the shared result contract, with the runtime-dependency
 * value on top. An undecodable-but-present file surfaces as one
 * asynchronous FAILED report (resolution here is asynchronous by
 * design). */
static int native_sdk_audio_load_path_internal(native_sdk_gtk_host_t *host, const char *path) {
    native_sdk_audio_release(host, 1);
    if (!native_sdk_load_gst_api()) return 3;
    if (!g_file_test(path, G_FILE_TEST_IS_REGULAR)) return 1;
    char *absolute = g_canonicalize_filename(path, NULL);
    char *uri = g_filename_to_uri(absolute ? absolute : path, NULL, NULL);
    g_free(absolute);
    if (!uri) return 2;
    const int attached = native_sdk_audio_attach(host, uri, 0);
    g_free(uri);
    if (!attached) {
        native_sdk_audio_release(host, 0);
        return 2;
    }
    host->audio.active = 1;
    return 0;
}

/* URL sources: verified cache entry first (plays as a plain local file,
 * no network), then a progressive stream with a parallel cache-filling
 * download. Returns 1 for the cache hit, 0 for a started stream, 2 when
 * the URL cannot be used, 3 without the backend; everything
 * asynchronous — readiness, stalls, natural end, network death —
 * arrives as audio reports. */
static int native_sdk_audio_load_url_internal(native_sdk_gtk_host_t *host, const char *url, const char *cache_path, uint64_t expected_bytes) {
    native_sdk_audio_release(host, 1);
    if (!native_sdk_load_gst_api()) return 3;
    if (!strstr(url, "://")) return 2;
    if (cache_path && cache_path[0]) {
        GStatBuf stat_buf;
        if (g_stat(cache_path, &stat_buf) == 0) {
            if (expected_bytes == 0 || (uint64_t)stat_buf.st_size == expected_bytes) {
                if (native_sdk_audio_load_path_internal(host, cache_path) == 0) {
                    host->audio.cache_entry_path = native_sdk_strndup(cache_path, strlen(cache_path));
                    return 1;
                }
            }
            /* Partial or stale: a bad cache entry never plays, and
             * never survives to fool the next lookup. */
            g_remove(cache_path);
        }
    }
    if (!native_sdk_audio_attach(host, url, 1)) {
        native_sdk_audio_release(host, 0);
        return 2;
    }
    host->audio.active = 1;
    host->audio.url_source = 1;
    /* A fresh stream has no bytes yet: buffering starts true and drops
     * when the pipeline actually starts rolling. */
    host->audio.buffering = 1;
    if (cache_path && cache_path[0]) {
        native_sdk_audio_download_t *job = calloc(1, sizeof(*job));
        if (job) {
            job->url = native_sdk_strndup(url, strlen(url));
            job->cache_path = native_sdk_strndup(cache_path, strlen(cache_path));
            job->expected_bytes = expected_bytes;
            if (job->url && job->cache_path) {
                host->audio.download_cancel = g_cancellable_new();
                job->cancel = g_object_ref(host->audio.download_cancel);
                GThread *thread = g_thread_new("native-sdk-audio-cache", native_sdk_audio_download_thread, job);
                g_thread_unref(thread); /* detached: the job owns its state */
            } else {
                free(job->url);
                free(job->cache_path);
                free(job);
            }
        }
    }
    return 0;
}

/* Audio entry points. All loop-thread only, like every other service
 * call: the runtime dispatches them from inside the main loop's event
 * callback. */

int native_sdk_gtk_audio_available(native_sdk_gtk_host_t *host) {
    (void)host;
    return native_sdk_load_gst_api() ? 1 : 0;
}

/* Spectrum analysis is a separate capability from playback: the
 * `spectrum` element ships in gst-plugins-good, packaged apart from
 * the playbin set, so a host can play audio yet honestly lack the
 * analyzer. Probed against the actual runtime variables — the core
 * library, the spectrum-only symbol slice, and the element factory —
 * exactly like the playbin probe in the loader above. */
int native_sdk_gtk_audio_spectrum_available(native_sdk_gtk_host_t *host) {
    (void)host;
    native_sdk_gst_api_t *gst = native_sdk_load_gst_api();
    if (!gst || !native_sdk_load_gst_spectrum_api()) return 0;
    void *spectrum_factory = gst->element_factory_find("spectrum");
    if (!spectrum_factory) return 0;
    g_object_unref(spectrum_factory);
    return 1;
}

int native_sdk_gtk_audio_load(native_sdk_gtk_host_t *host, const char *path, size_t path_len) {
    if (!host || !path || path_len == 0) return 2;
    char *copy = native_sdk_strndup(path, path_len);
    if (!copy) return 2;
    const int result = native_sdk_audio_load_path_internal(host, copy);
    free(copy);
    return result;
}

int native_sdk_gtk_audio_load_url(native_sdk_gtk_host_t *host, const char *url, size_t url_len, const char *cache_path, size_t cache_path_len, uint64_t expected_bytes) {
    if (!host || !url || url_len == 0) return 2;
    char *url_copy = native_sdk_strndup(url, url_len);
    char *cache_copy = cache_path_len > 0 ? native_sdk_strndup(cache_path, cache_path_len) : NULL;
    if (!url_copy) {
        free(cache_copy);
        return 2;
    }
    const int result = native_sdk_audio_load_url_internal(host, url_copy, cache_copy ? cache_copy : "", expected_bytes);
    free(url_copy);
    free(cache_copy);
    return result;
}

int native_sdk_gtk_audio_play(native_sdk_gtk_host_t *host) {
    if (!host || !host->audio.active) return 0;
    native_sdk_gtk_audio_t *audio = &host->audio;
    native_sdk_gst_api_t *gst = native_sdk_load_gst_api();
    audio->playing = 1;
    if (audio->ready) {
        /* Mid-refill the intent is recorded and the 100% buffering
         * report flips the pipeline to PLAYING. */
        if (!audio->refilling && gst && audio->playbin) gst->element_set_state(audio->playbin, NATIVE_SDK_GST_STATE_PLAYING);
    } else {
        /* Applied at preroll; readiness and stalls report through the
         * event stream, so play always "applies" — the same
         * asynchronous-by-nature contract as the other hosts. */
        audio->pending_play = 1;
    }
    native_sdk_audio_start_position_timer(host);
    return 1;
}

int native_sdk_gtk_audio_pause(native_sdk_gtk_host_t *host) {
    if (!host || !host->audio.active) return 0;
    native_sdk_gtk_audio_t *audio = &host->audio;
    native_sdk_gst_api_t *gst = native_sdk_load_gst_api();
    audio->playing = 0;
    audio->pending_play = 0;
    if (audio->ready && gst && audio->playbin) gst->element_set_state(audio->playbin, NATIVE_SDK_GST_STATE_PAUSED);
    native_sdk_audio_stop_position_timer(host);
    return 1;
}

int native_sdk_gtk_audio_stop(native_sdk_gtk_host_t *host) {
    if (!host) return 0;
    const int had_player = host->audio.active ? 1 : 0;
    /* Replacement or explicit stop: the cache download dies with the
     * playback (its next play streams and fills again). */
    native_sdk_audio_release(host, 1);
    return had_player;
}

int native_sdk_gtk_audio_seek(native_sdk_gtk_host_t *host, uint64_t position_ms) {
    if (!host || !host->audio.active) return 0;
    native_sdk_gtk_audio_t *audio = &host->audio;
    native_sdk_gst_api_t *gst = native_sdk_load_gst_api();
    if (audio->duration_ms > 0 && position_ms > audio->duration_ms) position_ms = audio->duration_ms;
    if (audio->ready && gst && audio->playbin) {
        /* A flushing seek repositions a paused transport in place —
         * the scrub lands paused at the new position. */
        gst->element_seek_simple(audio->playbin, NATIVE_SDK_GST_FORMAT_TIME, NATIVE_SDK_GST_SEEK_FLAG_FLUSH | NATIVE_SDK_GST_SEEK_FLAG_ACCURATE, (int64_t)position_ms * 1000000);
    } else {
        audio->has_pending_seek = 1;
        audio->pending_seek_ms = position_ms;
    }
    return 1;
}

int native_sdk_gtk_audio_set_volume(native_sdk_gtk_host_t *host, double volume) {
    if (!host || !host->audio.active) return 0;
    host->audio.volume = volume;
    /* Pipeline-local software volume (the SOFT_VOLUME flag above) — the
     * system mixer entry is never mutated. */
    if (host->audio.playbin) g_object_set(host->audio.playbin, "volume", volume, NULL);
    return 1;
}

typedef struct native_sdk_clipboard_read_state {
    GMainLoop *loop;
    char *text;
    gboolean failed;
} native_sdk_clipboard_read_state_t;

typedef struct native_sdk_clipboard_data_read_state {
    GMainLoop *loop;
    GBytes *bytes;
    gboolean failed;
} native_sdk_clipboard_data_read_state_t;

/* GDK reports a clipboard with nothing in the requested type, empty or
 * unowned included, as G_IO_ERROR_NOT_SUPPORTED or G_IO_ERROR_NOT_FOUND,
 * depending on the backend: both are empty reads. On X11 an owner that
 * lists a type but refuses to convert it also answers NOT_FOUND, so it
 * reads empty too. Any other error is a transfer that failed, such as an
 * owner that quit mid-read. */
static gboolean native_sdk_clipboard_read_error_failed(const GError *error) {
    return error &&
        !g_error_matches(error, G_IO_ERROR, G_IO_ERROR_NOT_SUPPORTED) &&
        !g_error_matches(error, G_IO_ERROR, G_IO_ERROR_NOT_FOUND);
}

static gboolean native_sdk_clipboard_is_plain_text(const char *mime_type, size_t mime_type_len) {
    return (mime_type_len == 4 && g_ascii_strncasecmp(mime_type, "text", 4) == 0) ||
        (mime_type_len == 10 && g_ascii_strncasecmp(mime_type, "text/plain", 10) == 0);
}

static size_t native_sdk_copy_bytes(char *buffer, size_t buffer_len, const void *bytes, size_t bytes_len) {
    if (!buffer || buffer_len == 0 || !bytes) return 0;
    size_t count = bytes_len < buffer_len ? bytes_len : buffer_len;
    if (count > 0) memcpy(buffer, bytes, count);
    return bytes_len;
}

static void native_sdk_clipboard_read_done(GObject *source, GAsyncResult *result, gpointer data) {
    native_sdk_clipboard_read_state_t *state = data;
    GError *error = NULL;
    state->text = gdk_clipboard_read_text_finish(GDK_CLIPBOARD(source), result, &error);
    state->failed = native_sdk_clipboard_read_error_failed(error);
    if (error) g_error_free(error);
    g_main_loop_quit(state->loop);
}

static void native_sdk_clipboard_data_splice_done(GObject *source, GAsyncResult *result, gpointer data) {
    native_sdk_clipboard_data_read_state_t *state = data;
    GError *error = NULL;
    if (g_output_stream_splice_finish(G_OUTPUT_STREAM(source), result, &error) < 0) {
        /* The owner offered the type but the transfer broke. */
        state->failed = TRUE;
        g_error_free(error);
    } else {
        state->bytes = g_memory_output_stream_steal_as_bytes(G_MEMORY_OUTPUT_STREAM(source));
    }
    g_object_unref(source);
    g_main_loop_quit(state->loop);
}

static void native_sdk_clipboard_data_read_done(GObject *source, GAsyncResult *result, gpointer data) {
    native_sdk_clipboard_data_read_state_t *state = data;
    GError *error = NULL;
    GInputStream *stream = gdk_clipboard_read_finish(GDK_CLIPBOARD(source), result, NULL, &error);
    if (!stream) {
        state->failed = native_sdk_clipboard_read_error_failed(error);
        if (error) g_error_free(error);
        g_main_loop_quit(state->loop);
        return;
    }
    /* Collect the stream asynchronously. When this process owns the
     * clipboard, GDK writes the content into the stream from this same
     * main loop, so a blocking read here would wait forever. */
    GOutputStream *memory = g_memory_output_stream_new_resizable();
    g_output_stream_splice_async(memory, stream,
        G_OUTPUT_STREAM_SPLICE_CLOSE_SOURCE | G_OUTPUT_STREAM_SPLICE_CLOSE_TARGET,
        G_PRIORITY_DEFAULT, NULL, native_sdk_clipboard_data_splice_done, state);
    g_object_unref(stream);
}

size_t native_sdk_gtk_clipboard_read_data(native_sdk_gtk_host_t *host, const char *mime_type, size_t mime_type_len, char *buffer, size_t buffer_len) {
    (void)host;
    if (!mime_type || mime_type_len == 0 || !buffer || buffer_len == 0) return 0;
    GdkDisplay *display = gdk_display_get_default();
    if (!display) return NATIVE_SDK_CLIPBOARD_READ_FAILED;
    GdkClipboard *clipboard = gdk_display_get_clipboard(display);
    if (!clipboard) return NATIVE_SDK_CLIPBOARD_READ_FAILED;
    if (!native_sdk_clipboard_is_plain_text(mime_type, mime_type_len)) {
        char *mime = native_sdk_strndup(mime_type, mime_type_len);
        if (!mime) return NATIVE_SDK_CLIPBOARD_READ_FAILED;
        const char *mime_types[] = { mime, NULL };
        native_sdk_clipboard_data_read_state_t data_state = {0};
        data_state.loop = g_main_loop_new(NULL, FALSE);
        if (!data_state.loop) {
            free(mime);
            return NATIVE_SDK_CLIPBOARD_READ_FAILED;
        }
        gdk_clipboard_read_async(clipboard, mime_types, G_PRIORITY_DEFAULT, NULL, native_sdk_clipboard_data_read_done, &data_state);
        g_main_loop_run(data_state.loop);
        g_main_loop_unref(data_state.loop);
        free(mime);
        if (data_state.failed) return NATIVE_SDK_CLIPBOARD_READ_FAILED;
        if (!data_state.bytes) return 0;
        gsize len = 0;
        const void *data = g_bytes_get_data(data_state.bytes, &len);
        size_t count = native_sdk_copy_bytes(buffer, buffer_len, data, len);
        g_bytes_unref(data_state.bytes);
        return count;
    }

    native_sdk_clipboard_read_state_t state = {0};
    state.loop = g_main_loop_new(NULL, FALSE);
    if (!state.loop) return NATIVE_SDK_CLIPBOARD_READ_FAILED;
    gdk_clipboard_read_text_async(clipboard, NULL, native_sdk_clipboard_read_done, &state);
    g_main_loop_run(state.loop);
    g_main_loop_unref(state.loop);
    if (state.failed) return NATIVE_SDK_CLIPBOARD_READ_FAILED;
    if (!state.text) return 0;
    size_t len = strlen(state.text);
    size_t count = native_sdk_copy_bytes(buffer, buffer_len, state.text, len);
    g_free(state.text);
    return count;
}

int native_sdk_gtk_clipboard_write_data(native_sdk_gtk_host_t *host, const char *mime_type, size_t mime_type_len, const char *bytes, size_t bytes_len) {
    (void)host;
    if (!mime_type || mime_type_len == 0 || (!bytes && bytes_len > 0)) return 0;
    GdkDisplay *display = gdk_display_get_default();
    if (!display) return -1;
    GdkClipboard *clipboard = gdk_display_get_clipboard(display);
    if (!clipboard) return -1;
    if (native_sdk_clipboard_is_plain_text(mime_type, mime_type_len)) {
        char *copy = native_sdk_strndup(bytes, bytes_len);
        if (!copy) return -1;
        /* What gdk_clipboard_set_text does, keeping the claim's result
         * that it drops: X11 refuses a claim XSetSelectionOwner did not
         * take. */
        GdkContentProvider *text_provider = gdk_content_provider_new_typed(G_TYPE_STRING, copy);
        free(copy);
        gboolean claimed = text_provider ? gdk_clipboard_set_content(clipboard, text_provider) : FALSE;
        if (text_provider) g_object_unref(text_provider);
        return claimed ? 1 : -1;
    }
    char *mime = native_sdk_strndup(mime_type, mime_type_len);
    if (!mime) {
        return -1;
    }
    GBytes *data = g_bytes_new(bytes, bytes_len);
    GdkContentProvider *provider = gdk_content_provider_new_for_bytes(mime, data);
    gboolean ok = provider ? gdk_clipboard_set_content(clipboard, provider) : FALSE;
    if (provider) g_object_unref(provider);
    g_bytes_unref(data);
    free(mime);
    return ok ? 1 : -1;
}

typedef struct native_sdk_file_dialog_state {
    GMainLoop *loop;
    GListModel *files;
    GFile *file;
} native_sdk_file_dialog_state_t;

static GtkWindow *native_sdk_parent_window(native_sdk_gtk_host_t *host) {
    for (int i = 0; i < host->window_count; i++) {
        if (host->windows[i].gtk_window) return host->windows[i].gtk_window;
    }
    return NULL;
}

static char *native_sdk_bytes_to_string(const char *bytes, size_t len) {
    return bytes && len > 0 ? native_sdk_strndup(bytes, len) : NULL;
}

/* The dialog builders hand back plain GObjects, keeping the GTK 4.10
 * dialog types out of file-scope signatures: against an older GTK this
 * file then fails only with the GTK-age diagnostics the GLib 2.72 receipt
 * allows (.github/scripts/glib272_error_allowlist.py). */
static GObject *native_sdk_new_open_dialog(const native_sdk_gtk_open_dialog_opts_t *opts) {
    GtkFileDialog *dialog = gtk_file_dialog_new();
    char *title = native_sdk_bytes_to_string(opts->title, opts->title_len);
    if (title) gtk_file_dialog_set_title(dialog, title);
    free(title);
    return G_OBJECT(dialog);
}

static GObject *native_sdk_new_save_dialog(const native_sdk_gtk_save_dialog_opts_t *opts) {
    GtkFileDialog *dialog = gtk_file_dialog_new();
    char *title = native_sdk_bytes_to_string(opts->title, opts->title_len);
    char *default_name = native_sdk_bytes_to_string(opts->default_name, opts->default_name_len);
    if (title) gtk_file_dialog_set_title(dialog, title);
    if (default_name) gtk_file_dialog_set_initial_name(dialog, default_name);
    free(title);
    free(default_name);
    return G_OBJECT(dialog);
}

static GObject *native_sdk_new_alert_dialog(const native_sdk_gtk_message_dialog_opts_t *opts, native_sdk_dialog_buttons_t *buttons) {
    /* The constructor requires a non-NULL printf-style format string. */
    GtkAlertDialog *dialog = gtk_alert_dialog_new("");
    char *title = native_sdk_bytes_to_string(opts->title, opts->title_len);
    char *message = native_sdk_bytes_to_string(opts->message, opts->message_len);
    char *informative = native_sdk_bytes_to_string(opts->informative_text, opts->informative_text_len);
    char *primary = native_sdk_bytes_to_string(opts->primary_button, opts->primary_button_len);
    char *secondary = native_sdk_bytes_to_string(opts->secondary_button, opts->secondary_button_len);
    char *tertiary = native_sdk_bytes_to_string(opts->tertiary_button, opts->tertiary_button_len);
    native_sdk_gtk_alert_text_t text = native_sdk_gtk_alert_text(title, message, informative);
    gtk_alert_dialog_set_message(dialog, text.heading);
    if (text.detail) gtk_alert_dialog_set_detail(dialog, text.detail);
    g_free(text.detail);

    const char *labels[] = { primary ? primary : "OK", secondary, tertiary };
    *buttons = native_sdk_dialog_buttons(secondary != NULL, tertiary != NULL);
    const char *visible[4] = { NULL };
    for (int i = 0; i < buttons->count; i++) visible[i] = labels[buttons->roles[i]];
    gtk_alert_dialog_set_buttons(dialog, visible);
    const int cancel_index = native_sdk_dialog_cancel_index(*buttons, opts->cancel_role);
    if (cancel_index >= 0) gtk_alert_dialog_set_cancel_button(dialog, cancel_index);
    free(title);
    free(message);
    free(informative);
    free(primary);
    free(secondary);
    free(tertiary);
    return G_OBJECT(dialog);
}

static void native_sdk_open_dialog_done(GObject *source, GAsyncResult *result, gpointer data) {
    native_sdk_file_dialog_state_t *state = data;
    GError *error = NULL;
    state->files = gtk_file_dialog_open_multiple_finish(GTK_FILE_DIALOG(source), result, &error);
    if (error) g_error_free(error);
    g_main_loop_quit(state->loop);
}

static void native_sdk_folder_dialog_done(GObject *source, GAsyncResult *result, gpointer data) {
    native_sdk_file_dialog_state_t *state = data;
    GError *error = NULL;
    state->files = gtk_file_dialog_select_multiple_folders_finish(GTK_FILE_DIALOG(source), result, &error);
    if (error) g_error_free(error);
    g_main_loop_quit(state->loop);
}

static void native_sdk_save_dialog_done(GObject *source, GAsyncResult *result, gpointer data) {
    native_sdk_file_dialog_state_t *state = data;
    GError *error = NULL;
    state->file = gtk_file_dialog_save_finish(GTK_FILE_DIALOG(source), result, &error);
    if (error) g_error_free(error);
    g_main_loop_quit(state->loop);
}

native_sdk_gtk_open_dialog_result_t native_sdk_gtk_show_open_dialog(native_sdk_gtk_host_t *host, const native_sdk_gtk_open_dialog_opts_t *opts, char *buffer, size_t buffer_len) {
    native_sdk_gtk_open_dialog_result_t result = {0};
    GtkFileDialog *dialog = GTK_FILE_DIALOG(native_sdk_new_open_dialog(opts));
    GtkWindow *parent = native_sdk_parent_window(host);
    native_sdk_file_dialog_state_t state = { .loop = g_main_loop_new(NULL, FALSE) };
    if (!state.loop) {
        g_object_unref(dialog);
        return result;
    }
    if (opts->allow_directories) {
        gtk_file_dialog_select_multiple_folders(dialog, parent, NULL, native_sdk_folder_dialog_done, &state);
    } else {
        gtk_file_dialog_open_multiple(dialog, parent, NULL, native_sdk_open_dialog_done, &state);
    }
    g_main_loop_run(state.loop);
    g_main_loop_unref(state.loop);
    if (state.files) {
        size_t offset = 0;
        int overflow = 0;
        guint count = g_list_model_get_n_items(state.files);
        for (guint i = 0; i < count; i++) {
            GFile *file = G_FILE(g_list_model_get_item(state.files, i));
            char *path = g_file_get_path(file);
            if (path) {
                size_t len = strlen(path);
                size_t needed = len + (result.count > 0 ? 1 : 0);
                if (needed <= buffer_len - offset) {
                    if (result.count > 0) buffer[offset++] = '\n';
                    memcpy(buffer + offset, path, len);
                    offset += len;
                    result.count++;
                } else {
                    overflow = 1;
                }
                g_free(path);
            }
            g_object_unref(file);
            if (overflow) break;
        }
        result.bytes_written = overflow ? native_sdk_overflow_size(buffer_len) : offset;
        g_object_unref(state.files);
    }
    g_object_unref(dialog);
    return result;
}

size_t native_sdk_gtk_show_save_dialog(native_sdk_gtk_host_t *host, const native_sdk_gtk_save_dialog_opts_t *opts, char *buffer, size_t buffer_len) {
    GtkFileDialog *dialog = GTK_FILE_DIALOG(native_sdk_new_save_dialog(opts));
    GtkWindow *parent = native_sdk_parent_window(host);
    native_sdk_file_dialog_state_t state = { .loop = g_main_loop_new(NULL, FALSE) };
    if (!state.loop) {
        g_object_unref(dialog);
        return 0;
    }
    gtk_file_dialog_save(dialog, parent, NULL, native_sdk_save_dialog_done, &state);
    g_main_loop_run(state.loop);
    g_main_loop_unref(state.loop);
    size_t written = 0;
    if (state.file) {
        char *path = g_file_get_path(state.file);
        if (path) {
            size_t len = strlen(path);
            if (len > buffer_len) {
                written = native_sdk_overflow_size(buffer_len);
            } else {
                written = len;
                memcpy(buffer, path, written);
            }
            g_free(path);
        }
        g_object_unref(state.file);
    }
    g_object_unref(dialog);
    return written;
}

typedef struct native_sdk_alert_state {
    GMainLoop *loop;
    int response;
} native_sdk_alert_state_t;

static void native_sdk_alert_done(GObject *source, GAsyncResult *result, gpointer data) {
    native_sdk_alert_state_t *state = data;
    GError *error = NULL;
    state->response = gtk_alert_dialog_choose_finish(GTK_ALERT_DIALOG(source), result, &error);
    if (error) {
        g_error_free(error);
        state->response = 0;
    }
    g_main_loop_quit(state->loop);
}

int native_sdk_gtk_show_message_dialog(native_sdk_gtk_host_t *host, const native_sdk_gtk_message_dialog_opts_t *opts) {
    native_sdk_dialog_buttons_t buttons;
    GtkAlertDialog *dialog = GTK_ALERT_DIALOG(native_sdk_new_alert_dialog(opts, &buttons));
    native_sdk_alert_state_t state = { .loop = g_main_loop_new(NULL, FALSE), .response = 0 };
    if (state.loop) {
        gtk_alert_dialog_choose(dialog, native_sdk_parent_window(host), NULL, native_sdk_alert_done, &state);
        g_main_loop_run(state.loop);
        g_main_loop_unref(state.loop);
    }
    g_object_unref(dialog);
    int role = native_sdk_dialog_button_role(buttons, state.response);
    return role >= 0 ? role : NATIVE_SDK_DIALOG_PRIMARY;
}

/* GTK's dialogs are asynchronous already; the blocking calls above only
 * wrap them in a nested loop. The asynchronous ones drop that loop: the
 * finish callback records the result and schedules a wake, and the
 * runtime collects it with poll. The callback never emits, because GTask
 * may run it inside the dispatch that cancelled the dialog. */

static void native_sdk_dialog_free(native_sdk_gtk_dialog_t *entry) {
    if (entry->dialog) g_object_unref(entry->dialog);
    if (entry->cancellable) g_object_unref(entry->cancellable);
    if (entry->paths) g_ptr_array_unref(entry->paths);
    free(entry);
}

static void native_sdk_dialog_unlink(native_sdk_gtk_host_t *host, native_sdk_gtk_dialog_t *entry) {
    for (native_sdk_gtk_dialog_t **link = &host->dialogs; *link; link = &(*link)->next) {
        if (*link == entry) {
            *link = entry->next;
            entry->next = NULL;
            return;
        }
    }
}

static native_sdk_gtk_dialog_t *native_sdk_dialog_find(native_sdk_gtk_host_t *host, uint64_t id) {
    for (native_sdk_gtk_dialog_t *entry = host->dialogs; entry; entry = entry->next) {
        if (entry->id == id) return entry;
    }
    return NULL;
}

/* A dialog the app or a window close cancelled reports cancelled, like
 * one the user dismissed; anything else that went wrong is a failure. */
static int native_sdk_dialog_error_outcome(const GError *error) {
    if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_CANCELLED)) return NATIVE_SDK_GTK_DIALOG_CANCELLED;
#if GTK_CHECK_VERSION(4, 10, 0)
    if (g_error_matches(error, GTK_DIALOG_ERROR, GTK_DIALOG_ERROR_DISMISSED) ||
        g_error_matches(error, GTK_DIALOG_ERROR, GTK_DIALOG_ERROR_CANCELLED)) {
        return NATIVE_SDK_GTK_DIALOG_CANCELLED;
    }
#endif
    return NATIVE_SDK_GTK_DIALOG_FAILED;
}

static gboolean native_sdk_dialog_wake_idle(gpointer data) {
    native_sdk_gtk_host_t *host = data;
    host->dialog_wake_source = 0;
    if (!host->did_shutdown) native_sdk_emit(host, (native_sdk_gtk_event_t){ .kind = NATIVE_SDK_GTK_EVENT_WAKE });
    return G_SOURCE_REMOVE;
}

static void native_sdk_dialog_finish(native_sdk_gtk_dialog_t *entry, GError *error) {
    if (error) {
        entry->outcome = native_sdk_dialog_error_outcome(error);
        g_error_free(error);
    }
    native_sdk_gtk_host_t *host = entry->host;
    if (!host) {
        /* The host went first (native_sdk_gtk_destroy detached this). */
        native_sdk_dialog_free(entry);
        return;
    }
    entry->finished = 1;
    entry->finish_serial = ++host->dialog_finish_serial;
    if (!host->dialog_wake_source) host->dialog_wake_source = g_idle_add(native_sdk_dialog_wake_idle, host);
}

static void native_sdk_dialog_add_file(native_sdk_gtk_dialog_t *entry, GFile *file) {
    char *path = file ? g_file_get_path(file) : NULL;
    if (path) g_ptr_array_add(entry->paths, path);
}

static void native_sdk_dialog_files_done(GObject *source, GAsyncResult *result, gpointer data) {
    native_sdk_gtk_dialog_t *entry = data;
    GError *error = NULL;
    GListModel *files = NULL;
    if (entry->folders) {
        files = gtk_file_dialog_select_multiple_folders_finish(GTK_FILE_DIALOG(source), result, &error);
    } else {
        files = gtk_file_dialog_open_multiple_finish(GTK_FILE_DIALOG(source), result, &error);
    }
    if (files) {
        guint count = g_list_model_get_n_items(files);
        for (guint i = 0; i < count; i++) {
            GFile *file = G_FILE(g_list_model_get_item(files, i));
            native_sdk_dialog_add_file(entry, file);
            g_object_unref(file);
        }
        g_object_unref(files);
    }
    if (!error) entry->outcome = entry->paths->len > 0 ? NATIVE_SDK_GTK_DIALOG_SELECTED : NATIVE_SDK_GTK_DIALOG_CANCELLED;
    native_sdk_dialog_finish(entry, error);
}

static void native_sdk_dialog_file_done(GObject *source, GAsyncResult *result, gpointer data) {
    native_sdk_gtk_dialog_t *entry = data;
    GError *error = NULL;
    /* Assigned rather than initialized, like `files` above: against an
     * older GTK that keeps the diagnostic to the receipt's
     * assignment-from-int shape (see the dialog builders). */
    GFile *file = NULL;
    file = gtk_file_dialog_save_finish(GTK_FILE_DIALOG(source), result, &error);
    if (file) {
        native_sdk_dialog_add_file(entry, file);
        g_object_unref(file);
    }
    if (!error) entry->outcome = entry->paths->len > 0 ? NATIVE_SDK_GTK_DIALOG_SELECTED : NATIVE_SDK_GTK_DIALOG_CANCELLED;
    native_sdk_dialog_finish(entry, error);
}

static void native_sdk_dialog_alert_done(GObject *source, GAsyncResult *result, gpointer data) {
    native_sdk_gtk_dialog_t *entry = data;
    GError *error = NULL;
    const int response = gtk_alert_dialog_choose_finish(GTK_ALERT_DIALOG(source), result, &error);
    if (!error) {
        entry->outcome = NATIVE_SDK_GTK_DIALOG_SELECTED;
        int role = native_sdk_dialog_button_role(entry->buttons, response);
        entry->button = role >= 0 ? role : NATIVE_SDK_DIALOG_PRIMARY;
    }
    native_sdk_dialog_finish(entry, error);
}

/* A closing window takes its dialogs down with it. */
static void native_sdk_cancel_dialogs_for_window(native_sdk_gtk_host_t *host, uint64_t window_id) {
    for (native_sdk_gtk_dialog_t *entry = host->dialogs; entry; entry = entry->next) {
        if (!entry->finished && entry->parent_window_id == window_id) g_cancellable_cancel(entry->cancellable);
    }
}

/* Host teardown: finished results are dropped, and open dialogs are
 * cancelled and left to free themselves when GTK reports them. */
static void native_sdk_detach_dialogs(native_sdk_gtk_host_t *host) {
    while (host->dialogs) {
        native_sdk_gtk_dialog_t *entry = host->dialogs;
        host->dialogs = entry->next;
        entry->next = NULL;
        if (entry->finished) {
            native_sdk_dialog_free(entry);
            continue;
        }
        entry->host = NULL;
        /* Last touch: the callback may run, and free entry, right here. */
        g_cancellable_cancel(entry->cancellable);
    }
}

int native_sdk_gtk_request_dialog(native_sdk_gtk_host_t *host, const native_sdk_gtk_dialog_request_t *request) {
    if (!host || !request || request->id == 0 || host->did_shutdown) return 0;
    if (native_sdk_dialog_find(host, request->id)) return 0;
    if ((request->kind == NATIVE_SDK_GTK_DIALOG_OPEN && !request->open_opts) ||
        (request->kind == NATIVE_SDK_GTK_DIALOG_SAVE && !request->save_opts) ||
        (request->kind == NATIVE_SDK_GTK_DIALOG_MESSAGE && !request->message_opts) ||
        request->kind < NATIVE_SDK_GTK_DIALOG_OPEN || request->kind > NATIVE_SDK_GTK_DIALOG_MESSAGE) {
        return 0;
    }
    native_sdk_gtk_dialog_t *entry = calloc(1, sizeof(*entry));
    if (!entry) return 0;
    entry->host = host;
    entry->id = request->id;
    entry->kind = request->kind;
    entry->outcome = NATIVE_SDK_GTK_DIALOG_CANCELLED;
    entry->cancellable = g_cancellable_new();
    entry->paths = g_ptr_array_new_with_free_func(g_free);
    native_sdk_gtk_window_t *win = request->parent_window_id != 0 ? native_sdk_find_window(host, request->parent_window_id) : NULL;
    GtkWindow *parent = win ? win->gtk_window : NULL;
    if (parent) entry->parent_window_id = request->parent_window_id;
    entry->next = host->dialogs;
    host->dialogs = entry;
    switch (request->kind) {
        case NATIVE_SDK_GTK_DIALOG_OPEN: {
            GtkFileDialog *dialog = GTK_FILE_DIALOG(native_sdk_new_open_dialog(request->open_opts));
            entry->dialog = G_OBJECT(dialog);
            entry->folders = request->open_opts->allow_directories != 0;
            if (entry->folders) {
                gtk_file_dialog_select_multiple_folders(dialog, parent, entry->cancellable, native_sdk_dialog_files_done, entry);
            } else {
                gtk_file_dialog_open_multiple(dialog, parent, entry->cancellable, native_sdk_dialog_files_done, entry);
            }
            break;
        }
        case NATIVE_SDK_GTK_DIALOG_SAVE: {
            GtkFileDialog *dialog = GTK_FILE_DIALOG(native_sdk_new_save_dialog(request->save_opts));
            entry->dialog = G_OBJECT(dialog);
            gtk_file_dialog_save(dialog, parent, entry->cancellable, native_sdk_dialog_file_done, entry);
            break;
        }
        default: {
            GtkAlertDialog *dialog = GTK_ALERT_DIALOG(native_sdk_new_alert_dialog(request->message_opts, &entry->buttons));
            entry->dialog = G_OBJECT(dialog);
            gtk_alert_dialog_choose(dialog, parent, entry->cancellable, native_sdk_dialog_alert_done, entry);
            break;
        }
    }
    return 1;
}

void native_sdk_gtk_cancel_dialog(native_sdk_gtk_host_t *host, uint64_t id) {
    if (!host) return;
    native_sdk_gtk_dialog_t *entry = native_sdk_dialog_find(host, id);
    if (entry && !entry->finished) g_cancellable_cancel(entry->cancellable);
}

int native_sdk_gtk_poll_dialog_result(native_sdk_gtk_host_t *host, char *buffer, size_t buffer_len, native_sdk_gtk_dialog_result_t *result) {
    if (!host || !result) return 0;
    native_sdk_gtk_dialog_t *oldest = NULL;
    for (native_sdk_gtk_dialog_t *entry = host->dialogs; entry; entry = entry->next) {
        if (entry->finished && (!oldest || entry->finish_serial < oldest->finish_serial)) oldest = entry;
    }
    if (!oldest) return 0;
    native_sdk_dialog_unlink(host, oldest);
    *result = (native_sdk_gtk_dialog_result_t){ .id = oldest->id, .outcome = oldest->outcome, .button = oldest->button };
    size_t offset = 0;
    size_t count = 0;
    for (guint i = 0; i < oldest->paths->len; i++) {
        const char *path = g_ptr_array_index(oldest->paths, i);
        const size_t len = strlen(path);
        const size_t needed = len + (count > 0 ? 1 : 0);
        if (!buffer || needed > buffer_len - offset) {
            /* More paths than the runtime holds: a failure, not a
             * silently shortened selection. */
            result->outcome = NATIVE_SDK_GTK_DIALOG_FAILED;
            offset = 0;
            count = 0;
            break;
        }
        if (count > 0) buffer[offset++] = '\n';
        memcpy(buffer + offset, path, len);
        offset += len;
        count++;
    }
    result->count = count;
    result->bytes_written = offset;
    native_sdk_dialog_free(oldest);
    return 1;
}
