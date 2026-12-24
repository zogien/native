/* Before any Windows header: see gpu_surface_renderer.h — the SDK's C++
 * min/max macros break the std::min/std::max calls on the MSVC target. */
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <wincred.h>
#include <objbase.h>
#include <commctrl.h>
#include <oleacc.h>
#include <wincodec.h>
#include <uxtheme.h>
#include <dwmapi.h>

#include <stdint.h>
#include "../credential_status.h"
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <climits>
#include <cmath>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "gpu_surface_renderer.h"
#include "../webview_window_drag.h"
#include "../webview_launches.h"
#include "../dialog_buttons.h"
#include "../webview_policy.h"
#include "../external_url_policy.h"
#include "../asset_range.h"
#include "../web_resource.h"

/* NATIVE_SDK_ALLOW_WEBVIEW2_STUB is the build graph's declaration that
 * this app uses no web layer, and it wins over header visibility: on a
 * machine where the WebView2 SDK headers happen to be reachable through
 * the system include paths, testing __has_include first would compile
 * the full embedded-WebView layer into a native-only build and
 * reintroduce the WebView2Loader.dll reference its executable must not
 * carry (canvas apps are unaffected by the stub). Without the define the
 * header is required: the WebView2 SDK is vendored
 * (third_party/webview2/include) and every web-declaring build graph
 * puts it on the include path, so a web build that cannot see it is
 * misconfigured — fail it loudly instead of shipping a host whose
 * WebView loads report WebViewNotFound at runtime. */
#if defined(NATIVE_SDK_ALLOW_WEBVIEW2_STUB)
#define NATIVE_SDK_HAS_WEBVIEW2 0
/* Deliberately NO compiler diagnostic in this branch — not even an
 * informational #pragma message. The stub is the expected, configured
 * state of every native-only Windows build, and zig renders every
 * clang diagnostic of a failing translation unit as `error:` (its
 * serialized clang diagnostics carry no severity into the error
 * bundle), so an informational note here masquerades as the
 * build-killing error the moment any unrelated real error appears
 * anywhere in this file. The teaching lives where it is actionable
 * instead: a stubbed host reports WebViewNotFound the moment an app
 * actually uses a WebView. */
#elif !__has_include(<WebView2.h>)
#error "WebView2.h not found: add third_party/webview2/include to the include path, or define NATIVE_SDK_ALLOW_WEBVIEW2_STUB to build without the embedded WebView layer"
#elif !__has_include(<wrl.h>)
/* WRL (ComPtr, Callback) lives in the Windows SDK's winrt directory. Zig's
 * mingw-w64 headers carry their own copy for the GNU targets, but Zig's
 * MSVC libc discovery puts only the SDK's ucrt/um/shared directories on
 * the include path, so the build graph adds Include/<version>/winrt for
 * MSVC web builds when it can locate an installed Windows 10/11 SDK. */
#error "wrl.h not found: the MSVC target needs the Windows SDK's Include/<version>/winrt directory on the include path; install the Windows 10/11 SDK, or define NATIVE_SDK_ALLOW_WEBVIEW2_STUB to build without the embedded WebView layer"
#else
#include <WebView2.h>
#include <wrl.h>
#define NATIVE_SDK_HAS_WEBVIEW2 1
#include "webview_protocol.h"
using Microsoft::WRL::ComPtr;
#endif

/* Media Foundation (the audio backend below) + WinHTTP (the audio cache
 * fill). initguid.h makes the DEFINE_GUID declarations in the MF headers
 * instantiate here (selectany), so no separate GUID import library is
 * needed — the same self-containment the WIC decoder uses further down.
 * Included last so only the Media Foundation GUIDs are affected. */
#include <initguid.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mferror.h>
#include <winhttp.h>

#ifndef CREATE_WAITABLE_TIMER_HIGH_RESOLUTION
#define CREATE_WAITABLE_TIMER_HIGH_RESOLUTION 0x00000002
#endif

/* WASAPI process-scoped loopback (the spectrum analysis capture below).
 * The activation-parameter declarations arrived with the Windows 10 2004
 * SDK in audioclientactivationparams.h; the mingw-w64 headers zig ships
 * do not carry that file yet, so the handful of structures are declared
 * locally when it is absent — byte-for-byte the OS ABI layout.
 * ActivateAudioInterfaceAsync itself is resolved from mmdevapi.dll at
 * runtime, so no new import library enters the build. */
#include <mmdeviceapi.h>
#include <audioclient.h>
#if __has_include(<audioclientactivationparams.h>)
#include <audioclientactivationparams.h>
#else
typedef enum {
    AUDIOCLIENT_ACTIVATION_TYPE_DEFAULT = 0,
    AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK = 1,
} AUDIOCLIENT_ACTIVATION_TYPE;

typedef enum {
    PROCESS_LOOPBACK_MODE_INCLUDE_TARGET_PROCESS_TREE = 0,
    PROCESS_LOOPBACK_MODE_EXCLUDE_TARGET_PROCESS_TREE = 1,
} PROCESS_LOOPBACK_MODE;

typedef struct {
    DWORD TargetProcessId;
    PROCESS_LOOPBACK_MODE ProcessLoopbackMode;
} AUDIOCLIENT_PROCESS_LOOPBACK_PARAMS;

typedef struct {
    AUDIOCLIENT_ACTIVATION_TYPE ActivationType;
    union {
        AUDIOCLIENT_PROCESS_LOOPBACK_PARAMS ProcessLoopbackParams;
    };
} AUDIOCLIENT_ACTIVATION_PARAMS;

#define VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK L"VAD\\Process_Loopback"
#endif

/* The COM class, interface, and property GUIDs the host passes by value.
 * The mingw-w64 headers declare them with DEFINE_GUID (instantiated by
 * initguid.h above, or carried by Zig's mingw import libraries), but the
 * Windows SDK's MIDL-generated headers only declare `extern const IID`
 * and leave the definitions to GUID libraries — mfuuid.lib for the Media
 * Foundation ones, none at all for the WASAPI and oleacc ones — so the
 * MSVC target fails to link them. Defined locally like the WIC GUIDs, so
 * both ABIs link the same self-contained host; the values are the Windows
 * SDK's (oleacc.h, mmdeviceapi.h, audioclient.h, mfobjects.h, mfidl.h). */
static const GUID kNativeSdkCLSID_AccPropServices = {0xb5f8350b, 0x0548, 0x48b1, {0xa6, 0xee, 0x88, 0xbd, 0x00, 0xb4, 0xa5, 0xe7}};
static const GUID kNativeSdkPROPID_ACC_NAME = {0x608d3df8, 0x8128, 0x4aa7, {0xa4, 0x28, 0xf5, 0x5e, 0x49, 0x26, 0x72, 0x91}};
static const GUID kNativeSdkCLSID_MMDeviceEnumerator = {0xbcde0395, 0xe52f, 0x467c, {0x8e, 0x3d, 0xc4, 0x57, 0x92, 0x91, 0x69, 0x2e}};
static const GUID kNativeSdkIID_IMMDeviceEnumerator = {0xa95664d2, 0x9614, 0x4f35, {0xa7, 0x46, 0xde, 0x8d, 0xb6, 0x36, 0x17, 0xe6}};
static const GUID kNativeSdkIID_IActivateAudioInterfaceCompletionHandler = {0x41d949ab, 0x9862, 0x444a, {0x80, 0xf6, 0xc2, 0x61, 0x33, 0x4d, 0xa5, 0xeb}};
static const GUID kNativeSdkIID_IAudioClient = {0x1cb9ad4c, 0xdbfa, 0x4c32, {0xb1, 0x78, 0xc2, 0xf5, 0x68, 0xa7, 0x03, 0xb2}};
static const GUID kNativeSdkIID_IAudioCaptureClient = {0xc8adbd64, 0xe71e, 0x48a0, {0xa4, 0xde, 0x18, 0x5c, 0x39, 0x5c, 0xd3, 0x17}};
static const GUID kNativeSdkIID_IMFAsyncCallback = {0xa27003cf, 0x2354, 0x4f2a, {0x8d, 0x6a, 0xab, 0x7c, 0xff, 0x15, 0x43, 0x7e}};
static const GUID kNativeSdkIID_IMFMediaSource = {0x279a808d, 0xaec7, 0x40c8, {0x9c, 0x6b, 0xa6, 0xb4, 0x92, 0xc7, 0x8a, 0x66}};
static const GUID kNativeSdkIID_IMFPresentationClock = {0x868ce85c, 0x8ea9, 0x4f55, {0xab, 0x82, 0xb0, 0x09, 0xa9, 0x10, 0xa8, 0x05}};
static const GUID kNativeSdkIID_IMFAudioStreamVolume = {0x76b1bbdb, 0x4ec8, 0x4f36, {0xb1, 0x06, 0x70, 0xa9, 0x31, 0x6d, 0xf5, 0x93}};

#include "toast_notifications.h"

namespace {

enum EventKind {
    kStart = 0,
    kFrame = 1,
    kShutdown = 2,
    kResize = 3,
    kWindowFrame = 4,
    kShortcut = 5,
    kNativeCommand = 6,
    kAppActivated = 7,
    kAppDeactivated = 8,
    kFilesDropped = 9,
    kMenuCommand = 10,
    kTrayAction = 11,
    kGpuSurfaceFrame = 12,
    kGpuSurfaceResize = 13,
    kGpuSurfaceInput = 14,
    kWake = 15,
    kTimer = 16,
    kAppearance = 17,
    kAudio = 18,
    kContextMenuAction = 19,
    kViewFocused = 20,
    kTrayCommand = 21,
    /* A toast click: command_name carries the toast's record token and
     * notification_activation the click kind (0 body, 1 action button). */
    kNotificationActivation = 22,
    /* A WebView lost its engine process: view_label names the view, and
     * the process_gone_* fields carry the platform.WebViewProcessGoneEvent
     * payload. */
    kWebViewProcessGone = 23,
    /* One step of a page's download: view_label names the view, and the
     * download_* fields carry the platform.WebViewDownloadEvent payload. */
    kWebViewDownload = 24,
    kWebViewNavigation = 25,
    kWebViewNewWindow = 26,
};

/* Wire values shared with platform.WebViewProcess and
 * platform.WebViewProcessGoneReason. */
constexpr int kWebViewProcessContent = 0;
constexpr int kWebViewProcessBrowser = 1;
constexpr int kWebViewGoneCrashed = 0;
constexpr int kWebViewGoneKilled = 1;
constexpr int kWebViewGoneOutOfMemory = 2;
constexpr int kWebViewGoneLaunchFailed = 3;
constexpr int kWebViewGoneExited = 4;
constexpr int kWebViewGoneUnknown = 5;

constexpr uint32_t kShortcutModifierPrimary = 1u << 0;
constexpr uint32_t kShortcutModifierCommand = 1u << 1;
constexpr uint32_t kShortcutModifierControl = 1u << 2;
constexpr uint32_t kShortcutModifierOption = 1u << 3;
constexpr uint32_t kShortcutModifierShift = 1u << 4;
constexpr size_t kMaxShortcuts = 64;
constexpr uint32_t kMenuCommandBase = 0x4000;
constexpr uint32_t kTrayCommandBase = 0x5000;
constexpr UINT kNotificationCallbackMessage = WM_APP + 42;
/* Posted from any thread (effect worker threads) via
 * native_sdk_windows_wake; the loop window emits kWake on the message
 * loop thread. */
constexpr UINT kWakeMessage = WM_APP + 43;
/* Posted from any thread via native_sdk_windows_request_frame; the loop
 * window emits ONE kFrame on the message loop thread. The automation
 * arrival watcher uses it so a queued command wakes an idle frame loop
 * without depending on the 16 ms frame pump. */
constexpr UINT kRequestFrameMessage = WM_APP + 44;
/* Posted from Media Foundation worker threads (the audio backend's event
 * pump and source resolver); the loop window hands the distilled note to
 * audioHandleSessionMessage on the message loop thread. */
constexpr UINT kAudioSessionMessage = WM_APP + 45;
/* Posted from the spectrum capture thread every ~40 ms; the loop window
 * snapshots the analysis bands and emits one SPECTRUM report on the loop
 * thread. A posted message rather than a loop-thread timer
 * on purpose: WM_TIMER is the lowest-priority message and a busy frame
 * loop starves it far below the contract cadence, while posted messages
 * keep their place in the queue. */
constexpr UINT kAudioSpectrumMessage = WM_APP + 46;
/* Posted by native_sdk_windows_show_context_menu (loop thread, but mid
 * event dispatch); the window procedure presents the pending app context
 * menu on a fresh loop turn — the same deferral the macOS host's
 * dispatch_async performs before popUpMenuPositioningItem. */
constexpr UINT kShowContextMenuMessage = WM_APP + 47;
/* Posted by queueWebViewEvent when a WebView2 callback queued something
 * for the app; the loop window delivers the queue on a fresh loop turn,
 * after the WebView2 callback has returned. */
constexpr UINT kDeliverWebViewEventsMessage = WM_APP + 48;
/* Posted by toast activation (a WinRT pool thread or the COM activator);
 * lparam owns a native_sdk_toast::Activation the loop window consumes. */
constexpr UINT kToastActivationMessage = WM_APP + 49;
/* Posted by a download's save-dialog thread when the user answered; the
 * loop window finishes the waiting downloads (finishDownloadPrompts). */
constexpr UINT kDownloadPromptMessage = WM_APP + 50;
constexpr UINT kResourceReplyMessage = WM_APP + 51;
constexpr const char *kAssetVirtualOrigin = "https://native-sdk-app.localhost";

constexpr int kViewWebView = 0;
constexpr int kViewToolbar = 1;
constexpr int kViewTitlebarAccessory = 2;
constexpr int kViewSidebar = 3;
constexpr int kViewStatusbar = 4;
constexpr int kViewSplit = 5;
constexpr int kViewStack = 6;
constexpr int kViewButton = 7;
constexpr int kViewTextField = 8;
constexpr int kViewSearchField = 9;
constexpr int kViewLabel = 10;
constexpr int kViewSpacer = 11;
constexpr int kViewGpuSurface = 12;
constexpr int kGpuBackendRequestAccelerated = 0;
constexpr int kGpuBackendRequestSoftware = 1;
constexpr int kViewCheckbox = 13;
constexpr int kViewToggle = 14;
constexpr int kViewProgressIndicator = 15;
constexpr int kViewSegmentedControl = 16;
constexpr int kViewIconButton = 17;
constexpr int kViewListItem = 18;

struct WindowsEvent {
    int kind;
    uint64_t window_id;
    double width;
    double height;
    double scale;
    double x;
    double y;
    int open;
    int focused;
    /* kWindowFrame: nonzero while the window is alive but hidden by its
     * close_policy (.hide intercepted WM_CLOSE). open stays 1 for the
     * window's whole hidden stretch. */
    int hidden;
    const char *label;
    size_t label_len;
    const char *title;
    size_t title_len;
    const char *shortcut_id;
    size_t shortcut_id_len;
    const char *shortcut_key;
    size_t shortcut_key_len;
    uint32_t shortcut_modifiers;
    const char *command_name;
    size_t command_name_len;
    const char *view_label;
    size_t view_label_len;
    const char *drop_paths;
    size_t drop_paths_len;
    uint32_t tray_item_id;
    uint64_t frame_index;
    uint64_t timestamp_ns;
    uint64_t frame_interval_ns;
    int nonblank;
    uint32_t sample_color;
    /* Concrete presenter and host-side cost for the most recent packet
     * accepted since the prior frame event. backend: 0 software/GDI,
     * 1 retained Direct2D. */
    int gpu_backend;
    uint64_t packet_decode_ns;
    uint64_t packet_draw_ns;
    /* Nonzero when the frame completed logically while the top-level
     * window was minimized (heartbeat pacing; nothing painted): its
     * timestamp is pacing policy, never a latency endpoint. */
    int occluded;
    /* The presenter lost its retained device resources. The runtime must
     * rebuild this completion as a full frame even when the scene itself
     * is otherwise unchanged. */
    int force_full_repaint;
    int input_kind;
    int button;
    double delta_x;
    double delta_y;
    const char *key_text;
    size_t key_text_len;
    const char *input_text;
    size_t input_text_len;
    int has_composition_cursor;
    size_t composition_cursor;
    uint64_t timer_id;
    int color_scheme;
    int reduce_motion;
    int high_contrast;
    int audio_kind;
    uint64_t audio_position_ms;
    uint64_t audio_duration_ms;
    int audio_playing;
    int audio_buffering;
    /* SPECTRUM report payload: the 32 band magnitude bytes on the
     * documented scale (log-spaced 50 Hz..16 kHz buckets, linear-in-dB
     * from -60 dBFS at 0 to full scale at 255). Zeros on every other
     * event kind — every emit site value-initializes the struct. */
    uint8_t audio_bands[32];
    /* kContextMenuAction payload (the macOS host's field names):
     * widget_id echoes the request's correlation token, menu_item_id is
     * the selected item's id (0 = dismissed without a selection). */
    uint64_t widget_id;
    uint32_t menu_item_id;
    /* Window events: nonzero while the window is maximized (IsZoomed).
     * Every emit carries the live value, so any frame event reports it. */
    int maximized;
    /* kNotificationActivation: 0 for a click on the toast itself, 1 for
     * its action button. */
    int notification_activation;
    /* kWebViewProcessGone: kWebViewProcess* and kWebViewGone* values, and
     * the process exit code or HRESULT when has_process_code is nonzero. */
    int process_gone_process;
    int process_gone_reason;
    int has_process_code;
    int64_t process_code;
    /* kWebViewDownload: the download's id, its kWebViewDownload* state,
     * its URL and its destination (empty until it has one). */
    uint64_t download_id;
    int download_state;
    const char *download_url;
    size_t download_url_len;
    const char *download_path;
    size_t download_path_len;
    const char *webview_url;
    size_t webview_url_len;
    int can_go_back;
    int can_go_forward;
    int webview_loading;
    const char *webview_title;
    size_t webview_title_len;
    int webview_error_reason;
    const char *webview_error_url;
    size_t webview_error_url_len;
};

/* One context-menu entry crossing the C ABI (the same shape the macOS
 * host takes). */
struct WindowsContextMenuItem {
    uint32_t item_id;
    const char *label;
    size_t label_len;
    int enabled;
    int separator;
};

struct WindowsOpenDialogOpts {
    const char *title;
    size_t title_len;
    const char *default_path;
    size_t default_path_len;
    const char *extensions;
    size_t extensions_len;
    int allow_directories;
    int allow_multiple;
};

struct WindowsOpenDialogResult {
    size_t count;
    size_t bytes_written;
};

struct WindowsSaveDialogOpts {
    const char *title;
    size_t title_len;
    const char *default_path;
    size_t default_path_len;
    const char *default_name;
    size_t default_name_len;
    const char *extensions;
    size_t extensions_len;
};

struct WindowsMessageDialogOpts {
    int style;
    const char *title;
    size_t title_len;
    const char *message;
    size_t message_len;
    const char *informative_text;
    size_t informative_text_len;
    const char *primary_button;
    size_t primary_button_len;
    const char *secondary_button;
    size_t secondary_button_len;
    const char *tertiary_button;
    size_t tertiary_button_len;
    int cancel_role; /* 0 = unspecified, 1 = secondary, 2 = tertiary */
};

/* An asynchronous dialog request: kind is kDialogOpen, kDialogSave or
 * kDialogMessage, with the matching options set. */
struct WindowsDialogRequest {
    uint64_t id;
    uint64_t parent_window_id;
    int kind;
    const WindowsOpenDialogOpts *open_opts;
    const WindowsSaveDialogOpts *save_opts;
    const WindowsMessageDialogOpts *message_opts;
};

/* A finished asynchronous dialog: outcome is kDialogSelected,
 * kDialogCancelled or kDialogFailed; paths are newline-joined. */
struct WindowsDialogResult {
    uint64_t id;
    int outcome;
    int button;
    size_t count;
    size_t bytes_written;
};

using EventCallback = void (*)(void *, const WindowsEvent *);
using BridgeCallback = void (*)(void *, uint64_t, const char *, size_t, const char *, size_t, const char *, size_t);

/* A window's PLACEMENT (window_placement_fn): its normal-state content
 * frame plus whether it is maximized over it. The units are the ones the
 * create path accepts back as a restored or explicit frame: the origin is
 * the content area's top-left in PHYSICAL virtual-screen pixels (screen
 * coordinates, never GetWindowPlacement's workspace coordinates), and the
 * size is the content size in LOGICAL points at the DPI of the monitor
 * the normal frame sits on. A physical origin names one point on one
 * monitor whatever the monitors' scales (logical virtual-screen
 * coordinates overlap or leave gaps between monitors of different
 * scales), and a logical size keeps a window the same apparent size when
 * it reopens on a monitor whose scale changed. Both round-trip exactly:
 * the origin is a whole pixel, and the size converts through the same
 * frame insets at the same DPI in both directions. */
struct WindowPlacementCache {
    bool valid = false;
    double x = 0;
    double y = 0;
    double width = 0;
    double height = 0;
    bool maximized = false;
};

/* initial_placement and restore_policy as the Zig side passes them
 * (initialPlacementInt, restorePolicyInt). */
constexpr int kInitialPlacementRestored = 0;
constexpr int kInitialPlacementExplicit = 1;
constexpr int kInitialPlacementDefault = 2;
constexpr int kRestorePolicyCenterOnPrimary = 1;

struct Window {
    uint64_t id = 1;
    HWND hwnd = nullptr;
    std::string label;
    std::string title;
    /* The requested frame until the window exists, then its last LIVE
     * content frame, refreshed on every emit while the native window
     * exists, hidden or not (a minimized window keeps the frame it had
     * before): the
     * origin in physical screen pixels, the size in logical points (the
     * units of WindowPlacementCache). Frame events report these, so the
     * close event after WM_DESTROY still carries real geometry. */
    double x = 0;
    double y = 0;
    double width = 720;
    double height = 480;
    double scale = 1.0;
    bool resizable = true;
    /* 0 standard, 1 hidden_inset, 2 hidden_inset_tall, 3 chromeless. The
     * hidden styles keep the FULL system frame and the DWM-drawn caption
     * buttons; only the caption band is handed to the client
     * (WM_NCCALCSIZE), so the app draws its header into the band while
     * min/max/close, snap layouts, and the resize borders stay the OS's
     * own. */
    int titlebar_style = 0;
    /* The styles the window was created with, minus the state bits
     * (WS_MAXIMIZE). Every content<->outer conversion uses these, so the
     * create path and the placement cache are exact inverses. */
    DWORD frame_style = 0;
    DWORD frame_ex_style = 0;
    /* Create-time placement: why the requested origin is there
     * (kInitialPlacement*), what to do when it is off screen
     * (kRestorePolicy*), and whether to open maximized over the
     * requested frame. */
    int initial_placement = kInitialPlacementDefault;
    int restore_policy = 0;
    bool initial_maximized = false;
    /* See WindowPlacementCache. Advanced only at settle points and kept
     * after WM_DESTROY clears hwnd: the close event's save asks after the
     * window is gone. */
    WindowPlacementCache placement;
    /* Between WM_ENTERSIZEMOVE and WM_EXITSIZEMOVE: the interactive move
     * or size loop is running, so frame changes do not settle. */
    bool in_size_move = false;
    /* Counts kWindowFrame emits, so a settle point can tell whether the
     * WM_MOVE/WM_SIZE it caused already carried the new placement. */
    uint64_t frame_events = 0;
    /* Declared content min-size floor for user resizes; axes <= 0 keep
     * the natural minimum (WM_GETMINMAXINFO applies the floor). */
    double min_width = 0;
    double min_height = 0;
    /* Creation-time overlay presentation. Installed before first show. */
    bool transparent = false;
    bool always_on_top = false;
    bool click_through = false;
    bool activate_on_show = true;
    bool show_on_first_present = false;
    bool shown = false;
    /* GetTickCount64 value captured when an on-first-present window is
     * created. The per-window frame timer owns the one-second safety
     * reveal; immediate/already shown windows do not consult it. */
    ULONGLONG deferred_show_started_ms = 0;
    /* Last DWMWA_CAPTION_COLOR pushed for the hidden styles (sampled
     * from the presented header pixels so the DWM caption material
     * behind the button cluster matches the app's header). */
    COLORREF hidden_caption_color = 0;
    bool hidden_caption_color_set = false;
    /* close_policy: 0 = quit (WM_CLOSE destroys; the default), 1 = hide
     * (WM_CLOSE hides — SW_HIDE — and the app keeps running behind its
     * tray icon, the Win32 tray-player shape). Applied right after
     * create via native_sdk_windows_set_window_close_policy. */
    int close_policy = 0;
    bool window_drag_regions = false;
    /* True while the .hide policy has this window off the glass; the
     * hwnd stays live and the map entry stays owned. */
    bool policy_hidden = false;
    /* The maximized state last reported to the runtime, so WM_SIZE emits
     * a frame event only when it changes. */
    bool maximized = false;
    /* Same-thread child kept above content children across the top
     * resize band (see syncTopResizeStrip); created on first need. */
    HWND top_resize_strip = nullptr;
};

/* One rectangle of a canvas view's window-drag mirror (runtime push,
 * view-local logical coordinates). `exclusion` rects are the
 * press-claiming widgets INSIDE a drag region — a point is draggable
 * only inside a region rect and outside every exclusion rect, the same
 * carve-out the runtime's own pointer walk applies. */
struct DragRegionRect {
    double x = 0;
    double y = 0;
    double width = 0;
    double height = 0;
    bool exclusion = false;
};

struct ChildWebView {
    bool visible = true;
    bool committed = false;
    bool same_document = false;
    uint64_t pending_navigation = 0; // provisional, until ContentLoading
    uint64_t loading_navigation = 0; // includes outstanding resources
    uint64_t title_request = 0;
    std::string pending_url;
    std::string reported_url;
    std::string reported_title;
    std::string failed_url;
    int load_error = 0;
    bool interrupted = false;
    BOOL reported_back = FALSE;
    BOOL reported_forward = FALSE;
    bool window_drag_script_ready = false;
    /* Changes with each WebView2 instance the view creates or relaunches.
     * Callbacks capture it, so those from a replaced engine are ignored. */
    uint64_t engine_generation = 0;
    uint64_t window_id = 1;
    HWND hwnd = nullptr;
    std::string label;
    std::string url;
    std::string source;
    int source_kind = 1;
    std::string asset_root;
    std::string asset_entry;
    std::string asset_origin;
    bool spa_fallback = false;
    double x = 0;
    double y = 0;
    double width = 0;
    double height = 0;
    double zoom = 1.0;
    int layer = 0;
    uint64_t creation_order = 0;
    bool transparent = false;
    bool bridge_enabled = false;
    bool window_drag_regions = false;
    bool frame_explicit = true;
    /* Engine lifecycle. `creating` runs from createChildWebView until its
     * controller arrives or creation fails. A view that is neither creating
     * nor holding a controller has lost its engine: its browser process
     * exited or creation failed. The HWND and the declarations above stay,
     * so relaunchChildWebView can rebuild the view in place. */
    bool creating = false;
    /* Set once this view has been relaunched. Window-drag initialization
     * failures stop the app only on a view's first creation. */
    bool relaunched = false;
    /* A replacement environment may start. Set once the current
     * environment's browser process has exited and released the user data
     * folder (ICoreWebView2Environment5::BrowserProcessExited), or when the
     * engine was lost in a way that cannot wait for that: a launch that
     * failed, or a controller WebView2 closed while its browser process goes
     * on serving other views. */
    bool browser_released = false;
    /* A reload or navigation arrived while the old browser process still
     * held the user data folder; relaunch once it is released. */
    bool relaunch_requested = false;
    /* The browser process that hosts the current controller, 0 if unknown. */
    uint32_t browser_pid = 0;
#if NATIVE_SDK_HAS_WEBVIEW2
    ComPtr<ICoreWebView2Controller> controller;
    ComPtr<ICoreWebView2> webview;
    ComPtr<ICoreWebView2DevToolsProtocolEventReceiver> request_sent, response_received, loading_failed;
    WebViewNavigationEvidence navigation_evidence;
    /* Held until the view is replaced or closed: the environment raises
     * BrowserProcessExited only while someone keeps it alive. */
    ComPtr<ICoreWebView2Environment> environment;
#endif
};

struct NativeView {
    uint64_t window_id = 1;
    HWND hwnd = nullptr;
    std::string label;
    std::string parent;
    std::string role;
    std::string accessibility_label;
    std::string text;
    std::string command;
    double x = 0;
    double y = 0;
    double width = 0;
    double height = 0;
    int kind = kViewLabel;
    int layer = 0;
    uint64_t creation_order = 0;
    bool visible = true;
    bool enabled = true;
    bool explicit_text = false;
    /* Portable creation request: accelerated maps to Direct2D on Windows;
     * software is an explicit opt-out that keeps this view on the reference
     * renderer plus GDI pixel presenter. */
    int gpu_backend_request = kGpuBackendRequestAccelerated;
    /* Retained Direct2D packet presenter. Transparent top-level windows
     * intentionally leave this unused and take the alpha-correct pixel
     * fallback because UpdateLayeredWindow cannot compose child HWNDs. */
    std::shared_ptr<WindowsGpuSurface> gpu_surface;
    /* Software-pixel fallback state (unrepresentable packet commands,
     * transparent top-level windows, or Direct2D device loss/resync). */
    std::vector<uint8_t> gpu_bgra;
    int gpu_buf_width = 0;
    int gpu_buf_height = 0;
    /* ONE frame-event scheduler per surface (the macOS design): every
     * producer that wants a frame event — runtime frame requests, pixel
     * presents (the completion analog), the pre-first-present placeholder
     * pump — funnels through gpuSurfaceScheduleFrameEmission, which keeps
     * at most one emission in flight. A process-owned high-resolution
     * waitable timer wakes an idle loop; a one-shot WM_TIMER is retained as
     * the compatibility fallback, and the outer message loop also drains due
     * emissions after every dispatched message so sustained input cannot
     * starve the lowest-priority WM_TIMER channel. Every path fires on the
     * frame-interval grid anchored at gpu_last_emit_ns. Producers landing while one is queued
     * fold into it: their facts (nonblank, sample color, buffer contents)
     * are already view state when the emission fires. gpu_presented flips
     * on the first present and retires the placeholder pump — from then on
     * frames are demand-driven, so an idle surface emits ZERO frame events
     * (the idle law the macOS host enforces). */
    bool gpu_emission_scheduled = false;
    bool gpu_presented = false;
    /* One-shot: the next scheduled emission must fire at grid
     * promptness even while minimized. Two producers set it — an input
     * dispatched to the surface (its responding frame is the
     * input-latency stamp's endpoint; see
     * native_sdk_windows_note_gpu_surface_input) and the FIRST present
     * (its emission carries the nonblank verdict automation reads).
     * Neither can sustain a spin. Cleared when the emission fires. */
    bool gpu_prompt_frame_pending = false;
    /* One-shot recovery request set by WM_PAINT after Direct2D target
     * loss. It rides the next frame event and forces a fresh full packet;
     * scheduling an ordinary idle completion would otherwise skip before
     * the presenter can reject a patch and request a resync. */
    bool gpu_force_full_repaint_pending = false;
    uint64_t gpu_last_emit_ns = 0;
    uint64_t gpu_frame_index = 0;
    double gpu_emitted_width = 0;
    double gpu_emitted_height = 0;
    double gpu_emitted_scale = 0;
    int gpu_nonblank = 0;
    uint32_t gpu_sample_color = 0;
    int gpu_backend = 0;
    uint64_t gpu_packet_decode_ns = 0;
    uint64_t gpu_packet_draw_ns = 0;
    /* Last device-pixel location sampled from the retained Direct2D
     * backing for hidden-titlebar caption contrast. Dirty packets that
     * do not cover this point must not synchronize the GPU target with
     * GDI merely to rediscover the cached window color. */
    bool gpu_caption_sample_valid = false;
    LONG gpu_caption_sample_x = 0;
    LONG gpu_caption_sample_y = 0;
    int gpu_pointer_down = 0;
    /* TrackMouseEvent(TME_LEAVE) armed for the current hover session:
     * set on the first WM_MOUSEMOVE, cleared by the WM_MOUSELEAVE it
     * buys, re-armed by the next move. */
    int gpu_mouse_tracking = 0;
    double gpu_pointer_x = 0;
    double gpu_pointer_y = 0;
    WCHAR gpu_pending_high_surrogate = 0;
    /* The WM_KEYDOWN just dispatched a registered shortcut, so every
     * already-translated WM_CHAR trailing it belongs to the SAME
     * keystroke and must not also type (AltGr raises Ctrl+Alt, so an
     * AltGr chord that matches a ctrl+alt accelerator would otherwise
     * both fire the accelerator and insert its composed text). Holds
     * across the whole translated burst; the next WM_KEYDOWN or
     * WM_KEYUP disarms it. */
    bool gpu_shortcut_ate_char = false;
    /* UTF-8 preedit last sent as ime_set_composition; empty = no active
     * composition. Mirrors gpu_preedit_text in the GTK host and markedText
     * in the AppKit host. */
    std::string gpu_ime_preedit;
    /* The runtime-pushed window-drag mirror (hidden-titlebar windows):
     * WM_NCHITTEST consults it so the markup's drag header behaves like
     * the system caption. */
    std::vector<DragRegionRect> drag_regions;
};

struct Shortcut {
    std::string id;
    std::string key;
    uint32_t modifiers = 0;
};

struct MenuItem {
    std::string label;
    std::string command;
    std::string key;
    uint32_t modifiers = 0;
    uint32_t command_id = 0;
    bool separator = false;
    bool enabled = true;
    bool checked = false;
};

struct Menu {
    std::string title;
    std::vector<MenuItem> items;
};

struct TrayItem {
    uint32_t id = 0;
    std::string label;
    std::string detail;
    std::string key;
    uint32_t modifiers = 0;
    uint32_t command_id = 0;
    int role = 0;
    bool separator = false;
    bool enabled = true;
};

/* Whether the host still exists, for WebView2 completions and events
 * that arrive after native_sdk_windows_destroy (they hold a weak
 * reference to this). WebView2 raises every callback on the thread that
 * created it, the loop thread, so a plain flag is enough: nothing off
 * the loop thread reads it. */
struct HostLifetime {
    bool alive = true;
};

constexpr int kDialogOpen = 0;
constexpr int kDialogSave = 1;
constexpr int kDialogMessage = 2;
constexpr int kDialogSelected = 0;
constexpr int kDialogCancelled = 1;
constexpr int kDialogFailed = 2;

/* One dialog: its options, copied so they outlive the call that passed
 * them, and for an asynchronous one (native_sdk_windows_request_dialog)
 * the state its thread shares with the loop and the result it hands
 * back. */
struct DialogRequest {
    uint64_t id = 0;
    uint64_t parent_window_id = 0;
    int kind = kDialogOpen;
    HWND owner = nullptr;
    std::string title;
    std::string default_path;
    std::string default_name;
    std::string extensions;
    bool allow_directories = false;
    bool allow_multiple = false;
    int style = 0;
    std::string message;
    std::string informative_text;
    std::string primary_button;
    std::string secondary_button;
    std::string tertiary_button;
    int cancel_role = 0;
    /* Under DialogQueue::mutex: the dialog's thread while it runs (zero
     * before and after), and whether the app asked to close it. */
    DWORD thread_id = 0;
    bool cancel_requested = false;
    /* Written by the dialog's thread before it queues the request. */
    int outcome = kDialogCancelled;
    int button = 0;
    std::vector<std::string> paths;
};

/* Where dialog threads report. Each asynchronous dialog runs modally on
 * a thread of its own, owned by its app window, as Chromium's shell
 * dialogs do: Windows disables the owner while it shows, and the loop
 * thread keeps pumping timers, wakes and WebView2. The threads hold this
 * and their request, never the Host, which may be destroyed first. */
struct DialogQueue {
    std::mutex mutex;
    /* Finished requests, oldest first, until poll takes them. */
    std::deque<std::shared_ptr<DialogRequest>> finished;
    /* The wake target, cleared when the host retires its loop window. */
    HWND loop_window = nullptr;
};

/* App timers (runtime `startTimer`) on the Win32 message loop: each slot
 * owns the SetTimer id kAppTimerIdBase + slot index, scheduled on the
 * host's loop window so WM_TIMER lands in loopWindowProc and closing an
 * app window never stops one. */
constexpr size_t kMaxAppTimers = 64;
constexpr UINT_PTR kAppTimerIdBase = 0x1000;
/* The 16 ms per-window frame-pump timer (SetTimer id on each top-level
 * window; distinct from the app-timer id range). */
constexpr UINT_PTR kFrameTimerId = 1;
constexpr ULONGLONG kDeferredShowDeadlineMs = 1000;

struct AppTimer {
    uint64_t id = 0;
    HWND hwnd = nullptr;
    bool repeats = false;
    bool in_use = false;
};

/* Cancellation handle for the audio cache-fill download: the host and
 * the detached download thread share it, so a replaced or stopped
 * playback can abandon the transfer without touching thread state. */
struct AudioDownloadCancel {
    std::atomic<bool> cancelled{false};
};

/* Band count of a SPECTRUM audio report — part of the event ABI on
 * every host (see the spectrum analysis section further down). */
constexpr size_t kAudioSpectrumBandCount = 32;

/* State shared between the loop thread and the detached spectrum
 * capture thread, download-cancel style: the loop thread flips `stop`
 * and drops its reference; the capture thread owns its own reference
 * and winds down without anyone blocking on a join. `bands` is the
 * freshest analysis snapshot; `hwnd` and `generation` are fixed before
 * the thread starts (the emission posts carry the generation so a
 * replaced capture's stragglers are dropped on the loop side). */
struct AudioSpectrumShared {
    std::atomic<bool> stop{false};
    std::mutex mutex;
    uint8_t bands[kAudioSpectrumBandCount] = {};
    HWND hwnd = nullptr;
    uint64_t generation = 0;
};

/* The loop-thread half of spectrum analysis: the live capture handle
 * (null while idle) and the running generation stamp. Deliberately
 * OUTSIDE AudioState — releaseSession resets that struct wholesale, and
 * the capture teardown must run as an explicit step, not a field wipe. */
struct AudioSpectrumState {
    std::shared_ptr<AudioSpectrumShared> shared;
    uint64_t generation = 0;
};

using AudioCapturePush = int (*)(void *context, int kind, int source,
    uint32_t sample_rate, uint8_t channels, uint64_t timestamp_ns,
    uint32_t frames, const uint8_t *pcm, size_t pcm_len);

struct AudioCaptureShared {
    std::atomic<bool> stop{false};
    int source = 0;
    uint32_t sample_rate = 48000;
    uint8_t channels = 1;
    AudioCapturePush push = nullptr;
    void *context = nullptr;
};

struct AudioCaptureState {
    std::shared_ptr<AudioCaptureShared> shared;
    std::thread worker;
};

/* One URL load's hand-over slot. The Media Foundation resolver (worker
 * thread) leaves the resolved source here and posts a note; the loop
 * thread collects it, or closes the slot when the load is replaced or
 * stopped and releases whatever arrives late. The mutex covers only the
 * hand-over itself, never a call out of the host. */
struct AudioSourceMailbox {
    std::mutex mutex;
    bool open = true;
    IMFMediaSource *source = nullptr;
};

/* The app's single audio player (see the audio section further down for
 * the backend rationale). All fields are message-loop-thread state; the
 * asynchronous URL source resolver hands its result over through
 * `resolve_mailbox` instead of writing here. */
struct AudioState {
    /* Bumped on every load/stop: worker-thread stragglers (resolver
     * completions, retired-session events) carry the generation they
     * were born with and are ignored when it no longer matches. */
    uint64_t generation = 0;
    bool active = false;
    bool url_source = false;
    /* Topology resolved: transport calls apply directly; before this
     * they queue as pending_play / pending seek. */
    bool ready = false;
    /* Transport intent (un-paused), the `playing` flag events carry. */
    bool playing = false;
    /* The honest buffering mirror: true from a stream's load until the
     * session actually starts, and across MEBufferingStarted/Stopped. */
    bool buffering = false;
    bool loaded_emitted = false;
    bool pending_play = false;
    bool has_pending_seek = false;
    bool position_timer_armed = false;
    float volume = 1.0f;
    uint64_t pending_seek_ms = 0;
    uint64_t duration_ms = 0;
    HWND timer_hwnd = nullptr;
    IMFMediaSession *session = nullptr;
    IMFMediaSource *source = nullptr;
    IMFPresentationClock *clock = nullptr;
    std::shared_ptr<AudioDownloadCancel> download_cancel;
    std::shared_ptr<AudioSourceMailbox> resolve_mailbox;
};

/* The one pending app context menu (menus are modal, so one at a time):
 * copied out of the service call's borrowed request memory, presented on
 * the next loop turn by the window procedure. */
struct PendingContextMenu {
    bool active = false;
    uint64_t window_id = 0;
    std::string view_label;
    /* Pointer location in LOGICAL points, view-local (the same space the
     * gpu-surface input path reports in). */
    double x = 0;
    double y = 0;
    uint64_t token = 0;
    struct Item {
        uint32_t id = 0;
        std::string label;
        bool enabled = true;
        bool separator = false;
    };
    std::vector<Item> items;
};

struct PopupMenu;

/* A keydown resolved against the app's key bindings, owned so the event
 * can be emitted after the callback that saw the key has returned. The
 * match itself happens while the key is current: the modifier state is
 * read then, and a later turn could see different keys held. */
struct ShortcutMatch {
    int kind = 0; // kShortcut, kMenuCommand, or kTrayAction
    uint64_t window_id = 0;
    std::string shortcut_id;
    std::string key;
    uint32_t modifiers = 0;
    std::string command;
    uint32_t tray_item_id = 0;
};

/* Something a WebView2 callback learned that the app must see, copied out
 * of the callback's arguments. WebView2 does not support running a nested
 * message loop or modal UI inside its callbacks, and its other callbacks
 * cannot run until the current one returns, so app code never runs there:
 * the callback queues one of these and the loop window delivers it on a
 * later turn (deliverWebViewEvents). */
struct DeferredWebViewEvent {
    /* ProcessGone reports an engine exit for one view; BrowserReleased
     * records that the view's browser process exited and let go of the user
     * data folder, and reports the engine lost if the view still held its
     * controller. Both name the view by key and engine generation, so a
     * report about an engine the view has since replaced is dropped. */
    enum class Kind { Bridge, Focus, Shortcut, OpenExternal, ProcessGone, BrowserReleased, Download, Navigation, NewWindow };
    Kind kind = Kind::Bridge;
    uint64_t window_id = 0;
    std::string view_key;
    std::string label;
    std::string message;
    std::string origin;
    ShortcutMatch shortcut;
    std::wstring url;
    uint64_t generation = 0;
    int process = 0;
    int reason = 0;
    bool has_process_code = false;
    int64_t process_code = 0;
    uint64_t timestamp_ns = 0;
    /* ProcessGone from failChildWebViewLaunch, which drops the controller
     * before it reports. */
    bool failed_launch = false;
    /* BrowserReleased: the browser process that exited, 0 if unknown. */
    uint32_t browser_pid = 0;
    /* Download: one step of a download, reported even if the view has
     * closed since. */
    uint64_t download_id = 0;
    int download_state = 0;
    std::string download_url;
    std::string download_path;
    std::string webview_url;
    BOOL can_go_back = FALSE;
    BOOL can_go_forward = FALSE;
    bool webview_loading = false;
    std::string webview_title;
    int webview_error_reason = 0;
    std::string webview_error_url;
};

struct WindowIconPair {
    HICON large_icon = nullptr;
    HICON small_icon = nullptr;
};

/* An icon file's last write time and size (iconFileStamp), both zero when
 * there is no file. */
struct IconFileStamp {
    uint64_t write_time = 0;
    uint64_t bytes = 0;
    bool operator==(const IconFileStamp &other) const { return write_time == other.write_time && bytes == other.bytes; }
};

/* The manifest's webview.context_menu, as native_sdk_windows_set_webview_
 * features hands it over (WebViewContextMenu's order). Outside the WebView2
 * guard: the stub build compiles the setter too. */
constexpr int kWebViewContextMenuBrowser = 0;
constexpr int kWebViewContextMenuEdit = 1;
constexpr int kWebViewContextMenuNone = 2;

/* The manifest's webview.downloads and webview.permissions answers, as
 * native_sdk_windows_set_webview_policies hands them over (the orders of
 * WebViewDownloads and WebViewPermissionPolicy). */
constexpr int kWebViewDownloadsAsk = 0;
constexpr int kWebViewDownloadsFolder = 1;
constexpr int kWebViewDownloadsDeny = 2;
constexpr int kWebViewPermissionAsk = 0;
constexpr int kWebViewPermissionAllow = 1;
constexpr int kWebViewPermissionDeny = 2;
/* Indices into Host::webview_permissions, in WebViewPermissions' order. */
constexpr size_t kPermissionCamera = 0;
constexpr size_t kPermissionMicrophone = 1;
constexpr size_t kPermissionGeolocation = 2;
constexpr size_t kPermissionNotifications = 3;
constexpr size_t kPermissionClipboardRead = 4;
constexpr size_t kPermissionKinds = 5;
/* Wire values shared with platform.WebViewDownloadState. */
constexpr int kWebViewDownloadStarted = 0;
constexpr int kWebViewDownloadCompleted = 1;
constexpr int kWebViewDownloadFailed = 2;
constexpr int kWebViewDownloadCancelled = 3;

/* A save dialog asking where one download goes (webview.downloads "ask").
 * Like an app dialog it runs modally on a thread of its own, owned by the
 * download's window, so the loop keeps running; the thread holds only this
 * and its queue, never the Host or a WebView2 object, and the loop thread
 * finishes the download when the answer is back (finishDownloadPrompts). */
struct DownloadPrompt {
    uint64_t id = 0;
    uint64_t window_id = 0;
    HWND owner = nullptr;
    std::wstring folder;
    std::wstring name;
    /* Under DownloadPromptQueue::mutex: the dialog's thread while it runs,
     * and whether the window closed or the host is going away. */
    DWORD thread_id = 0;
    bool cancel_requested = false;
    /* Written by the thread before it queues the prompt; empty when the
     * user cancelled, the prompt was cancelled, or the dialog failed. */
    std::wstring chosen;
};

struct DownloadPromptQueue {
    std::mutex mutex;
    std::deque<std::shared_ptr<DownloadPrompt>> finished;
    /* The wake target, cleared when the host retires its loop window. */
    HWND loop_window = nullptr;
};

#if NATIVE_SDK_HAS_WEBVIEW2
/* A download held by its deferral until its save dialog answers (loop
 * thread only). */
struct PendingDownload {
    std::shared_ptr<DownloadPrompt> prompt;
    ComPtr<ICoreWebView2DownloadStartingEventArgs> args;
    ComPtr<ICoreWebView2Deferral> deferral;
    ComPtr<ICoreWebView2DownloadOperation> operation;
    uint64_t window_id = 0;
    std::string label;
    std::string url;
};

/* A download writing to its destination, until it completes or stops. */
struct ActiveDownload {
    ComPtr<ICoreWebView2DownloadOperation> operation;
    EventRegistrationToken state_token = {};
    uint64_t window_id = 0;
    std::string label;
    std::string url;
    std::string path;
};
#endif

struct Host {
    const native_sdk_resource_router_t *resources = nullptr;
    bool window_drag_initialization_failed = false;
    uint64_t next_engine_generation = 1;
    HINSTANCE instance = GetModuleHandleW(nullptr);
    std::string app_name;
    std::string window_title;
    std::string bundle_id;
    std::string icon_path;
    /* Window icons loaded from icon_path, one large/small pair per DPI,
     * shared by every window at that DPI and destroyed with the host
     * after its windows (applyWindowIcon, destroyWindowIcons). */
    std::map<UINT, WindowIconPair> window_icons;
    /* The web profile the app resolved at startup, handed over right after
     * create (native_sdk_windows_set_web_profile): the folder to keep
     * WebView2 data in (UTF-8, empty for WebView2's own default), and
     * whether it is a data-directory override's isolated profile. */
    std::string web_profile;
    bool web_profile_isolated = false;
    /* The app's WebView settings (native_sdk_windows_set_webview_features),
     * applied to every WebView before its first navigation
     * (applyAppWebViewSettings): DevTools while the build allows
     * inspection, WebView2's browser keys and context menu unless the
     * manifest turns them off, page zoom and swipe navigation when it turns
     * them on. */
    bool webview_inspection = false;
    bool webview_browser_shortcuts = true;
    int webview_context_menu = kWebViewContextMenuBrowser;
    bool webview_zoom = false;
    bool webview_swipe_navigation = false;
    /* What a page's download does and how its permission requests are
     * answered (native_sdk_windows_set_webview_policies): kWebViewDownloads*
     * and, per kPermission* index, kWebViewPermission*. */
    int webview_downloads = kWebViewDownloadsAsk;
    int webview_permissions[kPermissionKinds] = {};
    /* Downloads by the id the app sees (loop thread only): those whose save
     * dialog has not answered and those writing to their destination. */
    uint64_t next_download_id = 1;
    /* Whether the first WebView has cleared the profile's saved states for
     * the kinds the manifest answers (resetSavedPermissionStates). */
    bool permission_states_reset = false;
    std::shared_ptr<DownloadPromptQueue> download_prompt_queue = std::make_shared<DownloadPromptQueue>();
#if NATIVE_SDK_HAS_WEBVIEW2
    std::map<uint64_t, PendingDownload> pending_downloads;
    std::map<uint64_t, ActiveDownload> active_downloads;
#endif
    /* The WebView2 user data folder every environment in this host
     * shares, resolved once on first use (webViewUserDataFolder). Empty
     * means WebView2's own default. */
    bool webview_user_data_folder_resolved = false;
    std::wstring webview_user_data_folder;
    /* While the loop runs, callback is dispatchEventToRuntime with this
     * host as its context; it forwards to runtime_callback. */
    EventCallback callback = nullptr;
    void *callback_context = nullptr;
    EventCallback runtime_callback = nullptr;
    void *runtime_context = nullptr;
    BridgeCallback bridge_callback = nullptr;
    void *bridge_context = nullptr;
    bool running = false;
    /* Runtime dispatches on the stack (RuntimeDispatchScope). Above
     * zero, the runtime queues a new event until the dispatch in
     * progress commits, so nothing it is handed runs synchronously. */
    int runtime_dispatch_depth = 0;
    /* kShutdown has been delivered (or is being delivered). The run
     * loop's exit and a session end can both reach it, and the app's
     * stop hook runs exactly once (deliverShutdown). */
    bool shutdown_delivered = false;
    /* A session end arrived inside a runtime dispatch: its shutdown is
     * queued behind that dispatch, and the loop exits once it unwinds
     * (endSession). */
    bool session_ending = false;
    std::map<uint64_t, Window> windows;
    std::map<std::string, ChildWebView> webviews;
    std::shared_ptr<WindowsGpuRenderer> gpu_renderer;
    std::map<std::string, NativeView> native_views;
    uint64_t next_child_order = 1;
    native_sdk_webview_policies_t webview_policies = {};
    std::vector<std::string> allowed_origins;
    std::vector<std::string> allowed_external_urls;
    std::vector<Shortcut> shortcuts;
    std::vector<Menu> menus;
    std::map<uint32_t, std::string> menu_commands;
    std::vector<TrayItem> tray_items;
    std::string tray_activation_command;
    std::string tray_alternate_activation_command;
    std::string tray_open_command;
    /* The icon's shell state, kept so Explorer's restart can add it again. */
    std::string tray_icon_path;
    std::string tray_tooltip;
    bool tray_visible = true;
    /* The icon loadNotificationIcon read for notification_icon_source at
     * notification_icon_size, kept so a shell update that leaves the icon
     * alone (a tooltip or visibility change, Explorer's TaskbarCreated)
     * neither reads nor decodes the file again. Null while loaded means
     * only the shared system default was found. Replaced when the path,
     * the size or the file (notification_icon_stamp: an app may redraw
     * its icon into the same file) changes; destroyed when the tray goes
     * and with the host (destroyNotificationIcon). */
    HICON notification_icon = nullptr;
    std::string notification_icon_source;
    int notification_icon_size = 0;
    IconFileStamp notification_icon_stamp;
    bool notification_icon_loaded = false;
    /* The window that owns the notification icon (ensureTrayWindow). */
    HWND tray_window = nullptr;
    int external_link_action = 0;
    /* The BrowserVersionString of the newest WebView2 environment, for
     * native_sdk_windows_web_engine_version; empty until a WebView has
     * created one. Written on the UI thread, read from any. */
    std::mutex engine_version_mutex;
    std::string engine_version;
    bool app_active = false;
    /* Follows the foreground across the app's own threads (setAppActive). */
    HWINEVENTHOOK foreground_hook = nullptr;
    bool notification_icon_added = false;
    /* Desktop notifications are toasts; the notification icon above
     * belongs to the tray alone. */
    native_sdk_toast::Center toasts;
    bool tray_active = false;
    AppTimer app_timers[kMaxAppTimers];
    /* Last emitted appearance values; -1 = nothing emitted yet, so the
     * post-start emission always fires and setting-change re-reads only
     * emit when something actually changed. */
    int appearance_color_scheme = -1;
    int appearance_reduce_motion = -1;
    int appearance_high_contrast = -1;
    /* Whether the CoInitializeEx in native_sdk_windows_create succeeded
     * and native_sdk_windows_destroy owes the balancing CoUninitialize. */
    bool com_initialized = false;
    /* Earliest retained-canvas frame deadline. The handle is lazy and only
     * armed while a surface has one emission in flight; MsgWait... folds it
     * into the UI-thread message pump without a helper thread or callback. */
    HANDLE gpu_frame_wake_timer = nullptr;
    AudioState audio;
    AudioSpectrumState spectrum;
    AudioCaptureState captures[2];
    PendingContextMenu context_menu;
    /* The popup menu now open (trackPopupMenu), whose rows the window
     * procedures measure and draw. */
    const PopupMenu *popup_menu = nullptr;
    std::shared_ptr<HostLifetime> lifetime = std::make_shared<HostLifetime>();
    /* The message loop's own target: a message-only window created with
     * the host on the loop thread and destroyed with it, so nothing
     * posted to the loop depends on which app windows are open. Read
     * from any thread (wake, frame requests), hence atomic; destroy
     * clears it before tearing the window down. */
    std::atomic<HWND> loop_window{nullptr};
    /* A posted kRequestFrameMessage is still queued: requests coalesce
     * until the loop window takes it. */
    std::atomic<bool> frame_request_pending{false};
    /* WebView2 events waiting for the app, in arrival order. One delivery
     * runs at a time: an event queued while the app is inside an earlier
     * one (a Bridge command showing a modal dialog) waits for it, the way
     * WebView2 itself holds later callbacks while one is running. */
    std::deque<DeferredWebViewEvent> webview_events;
    bool webview_events_posted = false;
    bool delivering_webview_events = false;
    /* WebView2 callbacks currently on the stack; app callbacks run only
     * at zero (see DeferredWebViewEvent). */
    int webview_callback_depth = 0;
    /* Asynchronous dialogs not yet polled, by id (loop thread only), and
     * the queue their threads report to. */
    std::map<uint64_t, std::shared_ptr<DialogRequest>> dialogs;
    std::shared_ptr<DialogQueue> dialog_queue = std::make_shared<DialogQueue>();
};

static std::string webViewKey(uint64_t window_id, const std::string &label);
static void cancelDialogsForWindow(Host *host, uint64_t window_id);
static void cancelAllDialogs(Host *host);
static void endViewDownloads(Host *host, uint64_t window_id, const std::string &label, int state);
static void cancelAllDownloads(Host *host);
static void finishDownloadPrompts(Host *host);
static void gpuSurfaceRefreshFrameWakeTimer(Host *host);
static void gpuSurfaceDestroyFrameWakeTimer(Host *host);

static std::string slice(const char *bytes, size_t len) {
    return bytes && len > 0 ? std::string(bytes, len) : std::string();
}

static std::string jsonStringLiteral(const std::string &value) {
    static const char hex[] = "0123456789abcdef";
    std::string out;
    out.reserve(value.size() + 2);
    out.push_back('"');
    for (unsigned char ch : value) {
        switch (ch) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (ch < 0x20) {
                    out += "\\u00";
                    out.push_back(hex[(ch >> 4) & 0xf]);
                    out.push_back(hex[ch & 0xf]);
                } else {
                    out.push_back(static_cast<char>(ch));
                }
                break;
        }
    }
    out.push_back('"');
    return out;
}

static std::wstring widen(const std::string &value) {
    if (value.empty()) return std::wstring();
    int count = MultiByteToWideChar(CP_UTF8, 0, value.data(), (int)value.size(), nullptr, 0);
    std::wstring out((size_t)count, L'\0');
    MultiByteToWideChar(CP_UTF8, 0, value.data(), (int)value.size(), out.data(), count);
    return out;
}

static std::wstring credentialTarget(const std::string &service, const std::string &account) {
    std::wstring service_wide = widen(service);
    std::wstring account_wide = widen(account);
    return L"native-sdk:" + std::to_wstring(service_wide.size()) + L":" + service_wide + account_wide;
}

static std::string narrow(const std::wstring &value) {
    if (value.empty()) return std::string();
    int count = WideCharToMultiByte(CP_UTF8, 0, value.data(), (int)value.size(), nullptr, 0, nullptr, nullptr);
    std::string out((size_t)count, '\0');
    WideCharToMultiByte(CP_UTF8, 0, value.data(), (int)value.size(), out.data(), count, nullptr, nullptr);
    return out;
}

static HWND parentWindow(Host *host) {
    if (!host) return nullptr;
    for (auto &entry : host->windows) {
        if (entry.second.hwnd) return entry.second.hwnd;
    }
    return nullptr;
}

/* Where loop-bound work goes: posted notes from worker threads and the
 * app-level timers. Never an app window — those close independently of
 * the loop, and their timers and queued posts die with them. */
static HWND loopWindow(Host *host) {
    return host ? host->loop_window.load(std::memory_order_acquire) : nullptr;
}

static void copyWideField(wchar_t *dest, size_t dest_len, const std::wstring &value) {
    if (!dest || dest_len == 0) return;
    size_t count = std::min(value.size(), dest_len - 1);
    if (count > 0) memcpy(dest, value.data(), count * sizeof(wchar_t));
    dest[count] = L'\0';
}

static NOTIFYICONDATAW notificationIconData(Host *host) {
    NOTIFYICONDATAW data = {};
    data.cbSize = sizeof(data);
    data.hWnd = host ? host->tray_window : nullptr;
    data.uID = 1;
    return data;
}

static HICON loadAppIcon(const std::string &icon_path, int size);
static IconFileStamp iconFileStamp(const std::string &icon_path);

/* After the icon is deleted from the notification area (the tray goes, or
 * the host). The system default is shared and never destroyed. */
static void destroyNotificationIcon(Host *host) {
    if (host->notification_icon) DestroyIcon(host->notification_icon);
    host->notification_icon = nullptr;
    host->notification_icon_source.clear();
    host->notification_icon_size = 0;
    host->notification_icon_stamp = IconFileStamp();
    host->notification_icon_loaded = false;
}

/* The tray icon at the small-icon size the notification area draws: the
 * tray's own icon path, else the app's icon_path, read like a window
 * icon (an .ico, or a PNG decoded through WIC, relative paths resolved
 * against a packaged layout), else the executable's embedded icon, else
 * the shared system default. The host owns the result and loads once per
 * path, size and file version, so an update checks the file's timestamp
 * and size but reads and decodes it only after it changed. When it loads
 * another, the one the shell may still show comes back in `retired` for
 * the caller to destroy once the shell has the new one. */
static HICON loadNotificationIcon(Host *host, HICON *retired) {
    *retired = nullptr;
    const std::string &path = !host->tray_icon_path.empty() ? host->tray_icon_path : host->icon_path;
    const int size = GetSystemMetrics(SM_CXSMICON);
    const IconFileStamp stamp = iconFileStamp(path);
    if (!host->notification_icon_loaded || host->notification_icon_size != size || host->notification_icon_source != path ||
        !(host->notification_icon_stamp == stamp)) {
        *retired = host->notification_icon;
        host->notification_icon = loadAppIcon(path, size);
        host->notification_icon_source = path;
        host->notification_icon_size = size;
        host->notification_icon_stamp = stamp;
        host->notification_icon_loaded = true;
    }
    return host->notification_icon ? host->notification_icon : LoadIconW(nullptr, MAKEINTRESOURCEW(32512));
}

/* Add the icon from the cached shell state, or update the one already
 * added. Every add sets NOTIFYICON_VERSION_4 again, as the docs require,
 * and NIF_SHOWTIP keeps the standard tooltip, which version 4 otherwise
 * suppresses. A hidden icon keeps its place through NIS_HIDDEN. */
static bool showNotificationIcon(Host *host) {
    if (!host) return false;
    NOTIFYICONDATAW data = notificationIconData(host);
    if (!data.hWnd) return false;
    data.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_SHOWTIP | NIF_STATE;
    data.uCallbackMessage = kNotificationCallbackMessage;
    data.dwState = host->tray_visible ? 0 : NIS_HIDDEN;
    data.dwStateMask = NIS_HIDDEN;
    HICON retired = nullptr;
    data.hIcon = loadNotificationIcon(host, &retired);
    const std::string &tooltip = host->tray_tooltip;
    std::wstring tip = widen(!tooltip.empty() ? tooltip : (host->app_name.empty() ? std::string("native-sdk") : host->app_name));
    copyWideField(data.szTip, ARRAYSIZE(data.szTip), tip);
    const bool add = !host->notification_icon_added;
    BOOL ok = Shell_NotifyIconW(add ? NIM_ADD : NIM_MODIFY, &data);
    if (retired) DestroyIcon(retired);
    if (!ok) return false;
    if (add) {
        data.uVersion = NOTIFYICON_VERSION_4;
        Shell_NotifyIconW(NIM_SETVERSION, &data);
    }
    host->notification_icon_added = true;
    return true;
}

static void removeNotificationIcon(Host *host) {
    if (!host || !host->notification_icon_added) return;
    NOTIFYICONDATAW data = notificationIconData(host);
    if (data.hWnd) Shell_NotifyIconW(NIM_DELETE, &data);
    host->notification_icon_added = false;
}

static bool initializeCom(bool *uninitialize) {
    *uninitialize = false;
    HRESULT hr = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
    if (SUCCEEDED(hr)) {
        *uninitialize = true;
        return true;
    }
    return false;
}

static void finishCom(bool uninitialize) {
    if (uninitialize) CoUninitialize();
}

static size_t overflowSize(size_t buffer_len) {
    return buffer_len == SIZE_MAX ? SIZE_MAX : buffer_len + 1;
}

static void setDialogTitle(IFileDialog *dialog, const char *title, size_t title_len) {
    if (!dialog || !title || title_len == 0) return;
    std::wstring title_wide = widen(slice(title, title_len));
    if (!title_wide.empty()) dialog->SetTitle(title_wide.c_str());
}

static void setDialogFolder(IFileDialog *dialog, const char *path, size_t path_len) {
    if (!dialog || !path || path_len == 0) return;
    std::wstring path_wide = widen(slice(path, path_len));
    if (path_wide.empty()) return;
    IShellItem *folder = nullptr;
    if (SUCCEEDED(SHCreateItemFromParsingName(path_wide.c_str(), nullptr, IID_PPV_ARGS(&folder))) && folder) {
        dialog->SetFolder(folder);
        folder->Release();
    }
}

static std::wstring fileDialogPattern(const char *extensions, size_t extensions_len) {
    std::string flat = slice(extensions, extensions_len);
    std::wstring pattern;
    size_t start = 0;
    while (start < flat.size()) {
        size_t end = flat.find(';', start);
        if (end == std::string::npos) end = flat.size();
        std::string ext = flat.substr(start, end - start);
        while (!ext.empty() && (ext.front() == ' ' || ext.front() == '\t')) ext.erase(ext.begin());
        while (!ext.empty() && (ext.back() == ' ' || ext.back() == '\t' || ext.back() == '\r')) ext.pop_back();
        if (!ext.empty()) {
            if (!pattern.empty()) pattern += L";";
            if (ext.find('*') != std::string::npos) {
                pattern += widen(ext);
            } else if (!ext.empty() && ext.front() == '.') {
                pattern += L"*" + widen(ext);
            } else {
                pattern += L"*." + widen(ext);
            }
        }
        start = end + 1;
    }
    return pattern;
}

static void setDialogFilters(IFileDialog *dialog, const char *extensions, size_t extensions_len) {
    std::wstring pattern = fileDialogPattern(extensions, extensions_len);
    if (!dialog || pattern.empty()) return;
    COMDLG_FILTERSPEC specs[2] = {
        { L"Matching files", pattern.c_str() },
        { L"All files", L"*.*" },
    };
    dialog->SetFileTypes(2, specs);
    dialog->SetFileTypeIndex(1);
}

static bool appendPathToBuffer(char *buffer, size_t buffer_len, size_t *offset, size_t *count, const std::wstring &path_wide) {
    std::string path = narrow(path_wide);
    if (path.empty()) return true;
    size_t needed = path.size() + (*count > 0 ? 1 : 0);
    if (needed > buffer_len - *offset) {
        *offset = overflowSize(buffer_len);
        return false;
    }
    if (*count > 0) buffer[(*offset)++] = '\n';
    memcpy(buffer + *offset, path.data(), path.size());
    *offset += path.size();
    *count += 1;
    return true;
}

static std::vector<std::string> parseNewlineList(const char *bytes, size_t len) {
    std::vector<std::string> result;
    if (!bytes || len == 0) return result;
    const char *start = bytes;
    const char *end = bytes + len;
    while (start < end) {
        const char *nl = static_cast<const char *>(memchr(start, '\n', (size_t)(end - start)));
        size_t seg_len = nl ? (size_t)(nl - start) : (size_t)(end - start);
        while (seg_len > 0 && (*start == ' ' || *start == '\t')) {
            ++start;
            --seg_len;
        }
        while (seg_len > 0 && (start[seg_len - 1] == ' ' || start[seg_len - 1] == '\t' || start[seg_len - 1] == '\r')) --seg_len;
        if (seg_len > 0) result.emplace_back(start, seg_len);
        start = nl ? nl + 1 : end;
    }
    return result;
}

static std::string originForUrl(const std::string &url) {
    if (url.empty() || url.rfind("about:", 0) == 0) return "zero://inline";
    size_t scheme_end = url.find("://");
    if (scheme_end == std::string::npos) {
        /* No authority. about:, data: and blob: are inline content; any
         * other scheme (mailto:, tel:, ms-settings:) names another app, so
         * it is "<scheme>://local" as the macOS host names it, and the
         * app's own zero://inline never covers it: external_links decides. */
        const size_t scheme_len = native_sdk_url_scheme_length(url.data(), url.size());
        if (scheme_len == 0 || native_sdk_url_scheme_is(url.data(), scheme_len, "about") || native_sdk_url_scheme_is(url.data(), scheme_len, "data") || native_sdk_url_scheme_is(url.data(), scheme_len, "blob")) return "zero://inline";
        std::string origin = url.substr(0, scheme_len);
        for (char &ch : origin) ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
        return origin + "://local";
    }
    if (url.compare(0, scheme_end, "file") == 0) return "file://local";
    size_t host_start = scheme_end + 3;
    size_t host_end = host_start;
    while (host_end < url.size() && url[host_end] != '/' && url[host_end] != '?' && url[host_end] != '#') ++host_end;
    if (host_end == host_start) return url.substr(0, scheme_end) + "://local";
    return url.substr(0, host_end);
}

static std::string trimLeadingPathSeparators(std::string value) {
    while (!value.empty() && (value.front() == '/' || value.front() == '\\')) value.erase(value.begin());
    return value;
}

static std::string assetOrigin(const ChildWebView &webview) {
    return webview.asset_origin.empty() ? std::string("zero://app") : webview.asset_origin;
}

static bool isHexDigit(char ch) {
    return (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F');
}

static unsigned char hexByte(char high, char low) {
    auto nibble = [](char ch) -> unsigned char {
        if (ch >= '0' && ch <= '9') return static_cast<unsigned char>(ch - '0');
        if (ch >= 'a' && ch <= 'f') return static_cast<unsigned char>(ch - 'a' + 10);
        return static_cast<unsigned char>(ch - 'A' + 10);
    };
    return static_cast<unsigned char>((nibble(high) << 4) | nibble(low));
}

static bool urlDecodePath(const std::string &value, std::string *out) {
    if (!out) return false;
    out->clear();
    for (size_t index = 0; index < value.size(); ++index) {
        char ch = value[index];
        if (ch == '%') {
            if (index + 2 >= value.size() || !isHexDigit(value[index + 1]) || !isHexDigit(value[index + 2])) return false;
            out->push_back(static_cast<char>(hexByte(value[index + 1], value[index + 2])));
            index += 2;
        } else {
            out->push_back(ch);
        }
    }
    return true;
}

static bool safeAssetRelativePath(const std::string &value) {
    if (value.empty()) return false;
    size_t start = 0;
    while (start <= value.size()) {
        size_t end = value.find('/', start);
        if (end == std::string::npos) end = value.size();
        std::string segment = value.substr(start, end - start);
        if (!segment.empty()) {
            if (segment == "." || segment == "..") return false;
            for (unsigned char ch : segment) {
                if (ch < 0x20 || ch == 0x7f || ch == '\\' || ch == ':') return false;
            }
        }
        if (end == value.size()) break;
        start = end + 1;
    }
    return true;
}

static std::string safeAssetEntryPath(const std::string &entry) {
    std::string clean_entry = trimLeadingPathSeparators(entry.empty() ? std::string("index.html") : entry);
    return safeAssetRelativePath(clean_entry) ? clean_entry : std::string("index.html");
}

static bool assetRelativePathFromUrl(const std::string &url, const std::string &entry, std::string *out) {
    if (!out) return false;
    std::string raw;
    size_t scheme_end = url.find("://");
    size_t path_start = scheme_end == std::string::npos ? std::string::npos : url.find('/', scheme_end + 3);
    if (path_start == std::string::npos) {
        raw = entry.empty() ? std::string("index.html") : entry;
    } else {
        size_t path_end = url.find_first_of("?#", path_start);
        raw = url.substr(path_start + 1, path_end == std::string::npos ? std::string::npos : path_end - path_start - 1);
    }

    std::string decoded;
    if (!urlDecodePath(raw, &decoded)) return false;
    decoded = trimLeadingPathSeparators(decoded);
    if (decoded.empty()) decoded = entry.empty() ? std::string("index.html") : trimLeadingPathSeparators(entry);
    if (!safeAssetRelativePath(decoded)) return false;
    *out = decoded;
    return true;
}

static std::string originAssetEntryUrl(const std::string &entry, const std::string &origin) {
    std::string clean_entry = safeAssetEntryPath(entry);
    std::string base = origin.empty() ? std::string("zero://app") : origin;
    if (!base.empty() && base.back() != '/') base.push_back('/');
    return base + clean_entry;
}

static std::string virtualAssetEntryUrl(const std::string &entry) {
    return originAssetEntryUrl(entry, kAssetVirtualOrigin);
}

static std::string urlQueryOrFragmentSuffix(const std::string &url) {
    size_t scheme_end = url.find("://");
    size_t search_start = scheme_end == std::string::npos ? 0 : scheme_end + 3;
    size_t suffix_start = url.find_first_of("?#", search_start);
    return suffix_start == std::string::npos ? std::string() : url.substr(suffix_start);
}

static std::string assetEntryUrl(const ChildWebView &webview) {
    if (!webview.url.empty() && originForUrl(webview.url) == assetOrigin(webview)) {
        std::string relative;
        if (assetRelativePathFromUrl(webview.url, webview.asset_entry, &relative)) {
            return virtualAssetEntryUrl(relative) + urlQueryOrFragmentSuffix(webview.url);
        }
    }
    return virtualAssetEntryUrl(webview.asset_entry);
}

static bool inheritAssetSourceForUrl(Host *host, uint64_t window_id, ChildWebView &webview, const std::string &url) {
    if (!host) return false;
    auto main = host->webviews.find(webViewKey(window_id, "main"));
    if (main == host->webviews.end() || main->second.source_kind != 2) return false;
    if (originForUrl(url) != assetOrigin(main->second)) return false;
    webview.source_kind = 2;
    webview.asset_root = main->second.asset_root;
    webview.asset_entry = main->second.asset_entry;
    webview.asset_origin = main->second.asset_origin;
    webview.spa_fallback = main->second.spa_fallback;
    return true;
}

static bool isInternalAssetUrl(const ChildWebView &webview, const std::string &url) {
    if (webview.source_kind != 2) return false;
    const std::string origin = originForUrl(url);
    if (!webview.asset_root.empty() && origin == kAssetVirtualOrigin) return true;
    return origin == assetOrigin(webview);
}

static std::string bridgeOriginForWebViewUrl(const ChildWebView &webview, const std::string &url) {
    return isInternalAssetUrl(webview, url) ? assetOrigin(webview) : originForUrl(url);
}

/* The resources\ directory of a packaged Windows artifact: `native
 * package` stages the executable in bin\ and the app-relative asset tree
 * in resources\ beside it. Empty when the executable is not in a bin\
 * directory. */
static const std::wstring &packagedResourcesDirectory() {
    static const std::wstring directory = [] {
        std::wstring path(MAX_PATH, L'\0');
        for (;;) {
            const DWORD length = GetModuleFileNameW(nullptr, path.data(), (DWORD)path.size());
            if (length == 0) return std::wstring();
            if (length < path.size()) {
                path.resize(length);
                break;
            }
            if (path.size() >= 32768) return std::wstring();
            path.resize(path.size() * 2);
        }
        const size_t exe_slash = path.find_last_of(L"\\/");
        if (exe_slash == std::wstring::npos) return std::wstring();
        const std::wstring bin = path.substr(0, exe_slash);
        const size_t bin_slash = bin.find_last_of(L"\\/");
        if (bin_slash == std::wstring::npos || CompareStringOrdinal(bin.c_str() + bin_slash + 1, -1, L"bin", -1, TRUE) != CSTR_EQUAL) return std::wstring();
        return bin.substr(0, bin_slash) + L"\\resources";
    }();
    return directory;
}

/* A relative WebView asset root names a directory of the packaged asset
 * tree when the app runs from a package, the tree the macOS host finds
 * in its bundle's Resources. In development it stays relative to the
 * working directory. */
static std::string assetRootPath(const std::string &root) {
    const bool absolute = !root.empty() && (root[0] == '\\' || root[0] == '/' || (root.size() > 1 && root[1] == ':'));
    if (!absolute) {
        const std::wstring &resources = packagedResourcesDirectory();
        if (!resources.empty()) {
            std::wstring candidate = resources;
            if (!root.empty() && root != ".") {
                std::wstring relative = widen(root);
                std::replace(relative.begin(), relative.end(), L'/', L'\\');
                candidate += L"\\" + relative;
            }
            const DWORD attributes = GetFileAttributesW(candidate.c_str());
            if (attributes != INVALID_FILE_ATTRIBUTES && (attributes & FILE_ATTRIBUTE_DIRECTORY) != 0) return narrow(candidate);
        }
    }
    return root.empty() ? std::string(".") : root;
}

static std::wstring assetFilePath(const ChildWebView &webview, const std::string &relative) {
    std::string path = assetRootPath(webview.asset_root);
    if (!path.empty() && path.back() != '/' && path.back() != '\\') path.push_back('\\');
    std::string native_relative = relative;
    std::replace(native_relative.begin(), native_relative.end(), '/', '\\');
    path += native_relative;
    return widen(path);
}

static bool regularFileExists(const std::wstring &path) {
    DWORD attrs = GetFileAttributesW(path.c_str());
    return attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

static bool readFileBytes(const std::wstring &path, std::string *out) {
    if (!out) return false;
    out->clear();
    HANDLE file = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return false;
    LARGE_INTEGER size = {};
    if (!GetFileSizeEx(file, &size) || size.QuadPart < 0) {
        CloseHandle(file);
        return false;
    }
    if (size.QuadPart == 0) {
        CloseHandle(file);
        return true;
    }
    out->resize(static_cast<size_t>(size.QuadPart));
    size_t offset = 0;
    while (offset < out->size()) {
        DWORD chunk = static_cast<DWORD>(std::min<size_t>(out->size() - offset, 64 * 1024));
        DWORD read = 0;
        if (!ReadFile(file, &(*out)[offset], chunk, &read, nullptr) || read == 0) {
            CloseHandle(file);
            return false;
        }
        offset += read;
    }
    CloseHandle(file);
    return true;
}

static bool policyWildcardPrefixHasPath(const std::string &prefix) {
    size_t scheme_end = prefix.find("://");
    if (scheme_end == std::string::npos) return false;
    size_t host_start = scheme_end + 3;
    if (host_start >= prefix.size()) return false;
    size_t slash = prefix.find('/', host_start);
    return slash != std::string::npos && slash > host_start;
}

static bool policyListMatches(const std::vector<std::string> &values, const std::string &url) {
    std::string origin = originForUrl(url);
    for (const std::string &value : values) {
        if (value == "*" || value == origin || value == url) return true;
        if (!value.empty() && value.back() == '*') {
            const std::string prefix = value.substr(0, value.size() - 1);
            if (policyWildcardPrefixHasPath(prefix) && url.rfind(prefix, 0) == 0) return true;
        }
    }
    return false;
}

/* security.navigation.external_links.allowed_urls against a URL a page
 * navigates to or asks a new window for, by the rules in
 * ../external_url_policy.h: "*" is every http(s) URL, other schemes only
 * when an entry names them. An entry that is exactly an http(s) URL's
 * origin, such as https://example.com, also allows the URL, as it always
 * has for page links (app code's openExternalUrl matches it exactly). */
static bool externalListMatches(const std::vector<std::string> &values, const std::string &url) {
    const bool web = native_sdk_url_is_web(url.data(), url.size()) != 0;
    const std::string origin = web ? originForUrl(url) : std::string();
    for (const std::string &value : values) {
        if (native_sdk_external_url_entry_matches(value.data(), value.size(), url.data(), url.size())) return true;
        if (web && value == origin) return true;
    }
    return false;
}

static size_t boundedWideLen(const wchar_t *text, size_t limit) {
    size_t len = 0;
    while (len < limit && text[len] != L'\0') ++len;
    return len;
}

static size_t copyBytesToBuffer(char *buffer, size_t buffer_len, const std::string &bytes) {
    if (!buffer || buffer_len == 0) return 0;
    size_t len = std::min(buffer_len, bytes.size());
    if (len > 0) memcpy(buffer, bytes.data(), len);
    return bytes.size();
}

static std::string lowerAscii(std::string value) {
    for (char &ch : value) ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
    return value;
}

static UINT htmlClipboardFormat() {
    static UINT format = RegisterClipboardFormatA("HTML Format");
    return format;
}

static UINT rtfClipboardFormat() {
    static UINT format = RegisterClipboardFormatA("Rich Text Format");
    return format;
}

static UINT clipboardFormatForMime(const char *mime_type, size_t mime_type_len) {
    std::string mime = lowerAscii(slice(mime_type, mime_type_len));
    if (mime == "text" || mime == "text/plain") return CF_UNICODETEXT;
    if (mime == "text/html") return htmlClipboardFormat();
    if (mime == "text/rtf" || mime == "application/rtf") return rtfClipboardFormat();
    return 0;
}

// What a clipboard read returns when the clipboard could not be read, as
// opposed to 0 for nothing in the requested format (the Zig side's
// clipboard_read_failed).
constexpr size_t kClipboardReadFailed = static_cast<size_t>(-1);
constexpr int kClipboardOpenRetries = 5;
constexpr DWORD kClipboardOpenRetryMs = 5;

// Open the clipboard owned by the host's loop window. With a NULL owner,
// EmptyClipboard leaves the clipboard without an owner, which the docs say
// makes SetClipboardData fail. Measured on Windows 10, the write succeeds,
// but a read on the same thread right after it gets NULL from
// GetClipboardData (100 ms later it works). Chromium owns the clipboard
// with a message window too.
//
// OpenClipboard fails while another program has the clipboard open, and
// programs open it for a moment all the time: clipboard managers and the
// clipboard history service reading each new copy, Remote Desktop syncing
// it. So keep trying for about 25 ms, 5 ms apart, as Chromium's
// ScopedClipboard and Tauri's arboard do, before calling the clipboard
// unavailable.
static bool openClipboardForHost(Host *host) {
    HWND owner = loopWindow(host);
    for (int retry = 0;; ++retry) {
        if (OpenClipboard(owner)) return true;
        if (retry == kClipboardOpenRetries) return false;
        Sleep(kClipboardOpenRetryMs);
    }
}

static bool patchCfHtmlOffset(std::string &header, const char *key, size_t value) {
    size_t index = header.find(key);
    if (index == std::string::npos) return false;
    index += strlen(key);
    if (index + 10 > header.size()) return false;
    char digits[11] = {};
    snprintf(digits, sizeof(digits), "%010zu", value);
    header.replace(index, 10, digits);
    return true;
}

static std::string htmlClipboardPayload(const std::string &fragment) {
    const std::string start_marker = "<!--StartFragment-->";
    const std::string end_marker = "<!--EndFragment-->";
    const std::string html_prefix = "<html><body>" + start_marker;
    const std::string html_suffix = end_marker + "</body></html>";
    std::string header =
        "Version:0.9\r\n"
        "StartHTML:0000000000\r\n"
        "EndHTML:0000000000\r\n"
        "StartFragment:0000000000\r\n"
        "EndFragment:0000000000\r\n";
    std::string html = html_prefix + fragment + html_suffix;
    size_t start_html = header.size();
    size_t start_fragment = start_html + html_prefix.size();
    size_t end_fragment = start_fragment + fragment.size();
    size_t end_html = start_html + html.size();
    patchCfHtmlOffset(header, "StartHTML:", start_html);
    patchCfHtmlOffset(header, "EndHTML:", end_html);
    patchCfHtmlOffset(header, "StartFragment:", start_fragment);
    patchCfHtmlOffset(header, "EndFragment:", end_fragment);
    return header + html;
}

static bool parseCfHtmlOffset(const std::string &payload, const char *key, size_t *out) {
    size_t index = payload.find(key);
    if (index == std::string::npos) return false;
    index += strlen(key);
    size_t value = 0;
    size_t digits = 0;
    while (index < payload.size() && payload[index] >= '0' && payload[index] <= '9') {
        value = value * 10 + static_cast<size_t>(payload[index] - '0');
        index++;
        digits++;
    }
    if (digits == 0) return false;
    *out = value;
    return true;
}

static std::string extractHtmlClipboardFragment(const std::string &payload) {
    size_t start = 0;
    size_t end = 0;
    if (parseCfHtmlOffset(payload, "StartFragment:", &start) &&
        parseCfHtmlOffset(payload, "EndFragment:", &end) &&
        start <= end &&
        end <= payload.size()) {
        return payload.substr(start, end - start);
    }
    return payload;
}

static UINT dpiForWindow(HWND hwnd);

/* A Win32 top-level window keeps keyboard ownership while focus lives
 * in any of its native child views. GetFocus() returns the CHILD HWND in
 * that case (GPU surfaces and hosted controls alike), so direct equality
 * with window.hwnd falsely reports the owning window blurred exactly
 * while its child is receiving keyboard input. Walking to GA_ROOT makes
 * the window-level flag match Win32's active focus tree. */
static bool windowOwnsKeyboardFocus(const Window &window) {
    if (!window.hwnd) return false;
    HWND focused = GetFocus();
    return focused && GetAncestor(focused, GA_ROOT) == window.hwnd;
}

/* Record the window's live content frame (see Window::x). Window
 * geometry crosses the runtime boundary with the SIZE in LOGICAL points:
 * the client rect is physical pixels, so it is divided by the window's
 * device scale. In a DPI-unaware process the reported DPI is 96 and the
 * two units coincide, so this stays the identity there. The ORIGIN stays
 * in physical screen pixels, the unit the placement cache and the create
 * path use, because logical virtual-screen coordinates are ambiguous
 * across monitors of different scales. A minimized window (0x0 client
 * parked at -32000) keeps the frame it had before it was minimized. */
static void refreshLiveGeometry(Window &window) {
    if (!window.hwnd || IsIconic(window.hwnd)) return;
    RECT client = {};
    if (!GetClientRect(window.hwnd, &client) || client.right <= client.left || client.bottom <= client.top) return;
    POINT origin = { 0, 0 };
    if (!ClientToScreen(window.hwnd, &origin)) return;
    const double scale = (double)dpiForWindow(window.hwnd) / 96.0;
    window.x = (double)origin.x;
    window.y = (double)origin.y;
    window.width = (double)(client.right - client.left) / scale;
    window.height = (double)(client.bottom - client.top) / scale;
    window.scale = scale;
}

static void emit(Host *host, Window &window, EventKind kind) {
    if (!host || !host->callback) return;
    refreshLiveGeometry(window);
    WindowsEvent event = {};
    event.kind = kind;
    event.window_id = window.id;
    event.width = window.width;
    event.height = window.height;
    event.scale = window.scale;
    event.x = window.x;
    event.y = window.y;
    event.open = window.hwnd != nullptr;
    event.focused = windowOwnsKeyboardFocus(window);
    event.hidden = window.policy_hidden ? 1 : 0;
    /* Live while the window exists; after WM_DESTROY, the state it last
     * reported (a window closed maximized says so on its close event). */
    event.maximized = window.hwnd ? (IsZoomed(window.hwnd) ? 1 : 0) : (window.maximized ? 1 : 0);
    if (kind == kWindowFrame) window.frame_events++;
    event.label = window.label.c_str();
    event.label_len = window.label.size();
    event.title = window.title.c_str();
    event.title_len = window.title.size();
    host->callback(host->callback_context, &event);
}

/* WM_SIZE runs for every maximize and restore, whoever started it: the
 * caption double-click, the system menu, Win+Up, a drag to the top edge,
 * or the app's own maximize call. A frame event on each transition keeps the runtime's
 * maximized state current; ordinary resizes emit nothing new. */
static void emitMaximizedTransition(Host *host, HWND hwnd) {
    if (!host || !hwnd) return;
    for (auto &entry : host->windows) {
        Window &window = entry.second;
        if (window.hwnd != hwnd) continue;
        const bool maximized = IsZoomed(hwnd) != FALSE;
        if (maximized == window.maximized) return;
        window.maximized = maximized;
        emit(host, window, kWindowFrame);
        return;
    }
}

static void emitFileDrop(Host *host, const Window &window, const std::string &paths) {
    if (!host || !host->callback || paths.empty()) return;
    WindowsEvent event = {};
    event.kind = kFilesDropped;
    event.window_id = window.id;
    event.drop_paths = paths.c_str();
    event.drop_paths_len = paths.size();
    host->callback(host->callback_context, &event);
}

static std::string droppedFilePaths(HDROP drop) {
    std::string paths;
    UINT count = DragQueryFileW(drop, 0xFFFFFFFF, nullptr, 0);
    for (UINT index = 0; index < count; ++index) {
        UINT len = DragQueryFileW(drop, index, nullptr, 0);
        if (len == 0) continue;
        std::wstring path((size_t)len + 1, L'\0');
        DragQueryFileW(drop, index, path.data(), len + 1);
        path.resize(len);
        std::string utf8_path = narrow(path);
        if (utf8_path.empty()) continue;
        if (!paths.empty()) paths.push_back('\0');
        paths += utf8_path;
    }
    return paths;
}

static std::string shortcutKeyFromWParam(WPARAM wparam) {
    if (wparam >= 'A' && wparam <= 'Z') return std::string(1, static_cast<char>('a' + (wparam - 'A')));
    if (wparam >= '0' && wparam <= '9') return std::string(1, static_cast<char>(wparam));
    switch (wparam) {
        case VK_ESCAPE: return "escape";
        case VK_RETURN: return "enter";
        case VK_TAB: return "tab";
        case VK_SPACE: return "space";
        case VK_BACK: return "backspace";
        case VK_LEFT: return "arrowleft";
        case VK_RIGHT: return "arrowright";
        case VK_UP: return "arrowup";
        case VK_DOWN: return "arrowdown";
        case VK_DELETE: return "delete";
        case VK_HOME: return "home";
        case VK_END: return "end";
        case VK_PRIOR: return "pageup";
        case VK_NEXT: return "pagedown";
        case VK_INSERT: return "insert";
        case VK_F1: return "f1";
        case VK_F2: return "f2";
        case VK_F3: return "f3";
        case VK_F4: return "f4";
        case VK_F5: return "f5";
        case VK_F6: return "f6";
        case VK_F7: return "f7";
        case VK_F8: return "f8";
        case VK_F9: return "f9";
        case VK_F10: return "f10";
        case VK_F11: return "f11";
        case VK_F12: return "f12";
        case VK_OEM_PLUS: return "=";
        case VK_OEM_MINUS: return "-";
        case VK_OEM_COMMA: return ",";
        case VK_OEM_PERIOD: return ".";
        case VK_OEM_2: return "/";
        case VK_OEM_1: return ";";
        case VK_OEM_7: return "'";
        case VK_OEM_4: return "[";
        case VK_OEM_6: return "]";
        case VK_OEM_5: return "\\";
        case VK_OEM_3: return "`";
        default: return std::string();
    }
}

static bool keyDown(int virtual_key) {
    return (GetKeyState(virtual_key) & 0x8000) != 0;
}

static bool shortcutKeyCanUseImplicitShift(const std::string &key) {
    if (key.size() != 1) return false;
    char ch = key[0];
    return (ch >= '0' && ch <= '9') ||
        ch == '=' || ch == '-' || ch == ',' ||
        ch == '.' || ch == '/' || ch == ';' || ch == '\'' ||
        ch == '[' || ch == ']' || ch == '\\' || ch == '`';
}

static bool shortcutModifiersMatch(uint32_t shortcut_modifiers, bool allow_implicit_shift) {
    bool needs_control = (shortcut_modifiers & kShortcutModifierControl) != 0 ||
        (shortcut_modifiers & kShortcutModifierPrimary) != 0;
    bool needs_command = (shortcut_modifiers & kShortcutModifierCommand) != 0;
    bool needs_option = (shortcut_modifiers & kShortcutModifierOption) != 0;
    bool needs_shift = (shortcut_modifiers & kShortcutModifierShift) != 0;
    bool has_control = keyDown(VK_CONTROL);
    bool has_command = keyDown(VK_LWIN) || keyDown(VK_RWIN);
    bool has_option = keyDown(VK_MENU);
    bool has_shift = keyDown(VK_SHIFT);
    bool shift_matches = needs_shift ? has_shift : (!has_shift || allow_implicit_shift);
    return has_control == needs_control &&
        has_command == needs_command &&
        has_option == needs_option &&
        shift_matches;
}

static const Window *windowForId(Host *host, uint64_t window_id) {
    if (!host) return nullptr;
    auto found = host->windows.find(window_id);
    if (found == host->windows.end()) return nullptr;
    return &found->second;
}

static const Window *windowForHwnd(Host *host, HWND hwnd) {
    if (!host) return nullptr;
    for (auto &entry : host->windows) {
        if (entry.second.hwnd == hwnd) return &entry.second;
    }
    return nullptr;
}

static std::string shortcutKeyLabel(const std::string &key) {
    if (key.size() == 1) {
        char ch = key[0];
        return std::string(1, static_cast<char>(std::toupper(static_cast<unsigned char>(ch))));
    }
    if (key == "escape") return "Esc";
    if (key == "enter") return "Enter";
    if (key == "tab") return "Tab";
    if (key == "space") return "Space";
    if (key == "backspace") return "Backspace";
    if (key == "arrowleft") return "Left";
    if (key == "arrowright") return "Right";
    if (key == "arrowup") return "Up";
    if (key == "arrowdown") return "Down";
    if (key == "delete") return "Del";
    if (key == "home") return "Home";
    if (key == "end") return "End";
    if (key == "pageup") return "PgUp";
    if (key == "pagedown") return "PgDn";
    if (key == "insert") return "Ins";
    if (key.size() >= 2 && key.size() <= 3 && key[0] == 'f' &&
        std::isdigit(static_cast<unsigned char>(key[1]))) {
        std::string label = key;
        label[0] = 'F';
        return label;
    }
    return key;
}

static std::string shortcutSuffix(const std::string &key, uint32_t modifiers) {
    if (key.empty()) return std::string();
    std::string suffix = "\t";
    bool has_prefix = false;
    auto append = [&](const char *value) {
        if (has_prefix) suffix += "+";
        suffix += value;
        has_prefix = true;
    };
    if ((modifiers & kShortcutModifierPrimary) != 0 || (modifiers & kShortcutModifierControl) != 0) append("Ctrl");
    if ((modifiers & kShortcutModifierCommand) != 0) append("Win");
    if ((modifiers & kShortcutModifierOption) != 0) append("Alt");
    if ((modifiers & kShortcutModifierShift) != 0) append("Shift");
    if (has_prefix) suffix += "+";
    suffix += shortcutKeyLabel(key);
    return suffix;
}

static std::string menuShortcutSuffix(const MenuItem &item) {
    return shortcutSuffix(item.key, item.modifiers);
}

static HMENU buildMenuBar(Host *host) {
    if (!host || host->menus.empty()) return nullptr;
    HMENU menu_bar = CreateMenu();
    if (!menu_bar) return nullptr;

    for (const Menu &menu : host->menus) {
        HMENU popup = CreatePopupMenu();
        if (!popup) {
            DestroyMenu(menu_bar);
            return nullptr;
        }
        for (const MenuItem &item : menu.items) {
            if (item.separator) {
                AppendMenuW(popup, MF_SEPARATOR, 0, nullptr);
                continue;
            }
            UINT flags = MF_STRING;
            if (!item.enabled) flags |= MF_GRAYED;
            if (item.checked) flags |= MF_CHECKED;
            std::wstring label = widen(item.label + menuShortcutSuffix(item));
            AppendMenuW(popup, flags, item.command_id, label.c_str());
        }
        std::wstring title = widen(menu.title);
        AppendMenuW(menu_bar, MF_POPUP, reinterpret_cast<UINT_PTR>(popup), title.c_str());
    }

    return menu_bar;
}

static void applyMenusToWindow(Host *host, Window &window) {
    if (!host || !window.hwnd) return;
    HMENU old_menu = GetMenu(window.hwnd);
    HMENU new_menu = buildMenuBar(host);
    SetMenu(window.hwnd, new_menu);
    DrawMenuBar(window.hwnd);
    if (old_menu) DestroyMenu(old_menu);
}

static bool emitMenuCommandForId(Host *host, HWND hwnd, uint32_t command_id) {
    if (!host || !host->callback) return false;
    auto found = host->menu_commands.find(command_id);
    if (found == host->menu_commands.end()) return false;
    const Window *window = windowForHwnd(host, hwnd);
    if (!window) return false;
    WindowsEvent event = {};
    event.kind = kMenuCommand;
    event.window_id = window->id;
    event.command_name = found->second.c_str();
    event.command_name_len = found->second.size();
    host->callback(host->callback_context, &event);
    return true;
}

static bool emitTrayActionForCommandId(Host *host, const std::vector<TrayItem> &items, uint32_t command_id) {
    if (!host || !host->callback) return false;
    for (const TrayItem &item : items) {
        if (item.separator || item.command_id != command_id) continue;
        WindowsEvent event = {};
        event.kind = kTrayAction;
        event.tray_item_id = item.id;
        host->callback(host->callback_context, &event);
        return true;
    }
    return false;
}

/* The tray belongs to no app window (its own window owns the icon), so
 * its commands name the first open window, like toast activations, or
 * window 1 when none is open. */
static bool emitStatusCommand(Host *host, const std::string &command) {
    if (!host || !host->callback || command.empty()) return false;
    HWND hwnd = parentWindow(host);
    const Window *window = hwnd ? windowForHwnd(host, hwnd) : nullptr;
    WindowsEvent event = {};
    event.kind = kTrayCommand;
    event.window_id = window ? window->id : 1;
    event.command_name = command.c_str();
    event.command_name_len = command.size();
    host->callback(host->callback_context, &event);
    return true;
}

/* A toast click, on the loop thread. A click on the toast itself brings
 * the app forward, as clicking a notification does on every desktop; an
 * action button only dispatches. A window the app hid stays hidden: the
 * app decides through its activation command. The binding lookup happens
 * in the platform layer, which drops tokens it does not know. */
static void deliverToastActivation(Host *host, const native_sdk_toast::Activation &activation) {
    if (!host) return;
    HWND hwnd = parentWindow(host);
    if (activation.kind == 0 && hwnd && IsWindowVisible(hwnd)) {
        if (IsIconic(hwnd)) ShowWindow(hwnd, SW_RESTORE);
        SetForegroundWindow(hwnd);
    }
    if (activation.token.empty() || !host->callback) return;
    const Window *window = hwnd ? windowForHwnd(host, hwnd) : nullptr;
    WindowsEvent event = {};
    event.kind = kNotificationActivation;
    event.window_id = window ? window->id : 1;
    event.command_name = activation.token.c_str();
    event.command_name_len = activation.token.size();
    event.notification_activation = activation.kind;
    host->callback(host->callback_context, &event);
}

/* ------------------------------------------------------------------------
 * Popup menus: the tray menu and the app's context menus.
 *
 * TrackPopupMenu still owns the menu (its window, keyboard, dismissal and
 * accessibility); the SDK only draws the rows, because the stock ones stay
 * light under a dark theme and look dated. Each row is an ordinary string
 * row that is then switched to MFT_OWNERDRAW: it keeps its string, and with
 * it first-letter selection and the name screen readers announce (measured
 * on Windows 10 against stock rows, through MSAA and UI Automation), so it
 * needs neither WM_MENUCHAR nor MSAAMENUINFO. Under high contrast the rows
 * are left as the system draws them. */

static UINT systemDpi();
static UINT dpiForMonitor(HMONITOR monitor);
static bool windowsAppsUseDarkTheme();
static bool highContrastEnabled();

struct PopupMenuRow {
    UINT command_id = 0;
    /* As AppendMenuW takes it: a literal `&` doubled, a tab before the
     * shortcut. */
    std::wstring text;
    bool enabled = true;
    bool separator = false;
    /* What WM_MEASUREITEM answers. */
    SIZE size = {};
};

/* What a menu's look depends on, read each time one opens. */
struct PopupMenuLook {
    UINT dpi = 96;
    bool dark = false;
    bool high_contrast = false;
};

/* Neutral grey levels. */
struct PopupMenuColors {
    BYTE background;
    BYTE hover;
    BYTE separator;
    BYTE text;
    BYTE disabled;
    BYTE shortcut;
};

constexpr PopupMenuColors kPopupMenuLight = { 251, 238, 229, 28, 150, 120 };
constexpr PopupMenuColors kPopupMenuDark = { 43, 58, 62, 240, 130, 160 };

/* Sizes at 96 DPI. */
constexpr int kPopupMenuRowHeight = 32;
constexpr int kPopupMenuSeparatorHeight = 9;
constexpr int kPopupMenuMinWidth = 190;
constexpr int kPopupMenuTextInset = 17;
constexpr int kPopupMenuTextPadding = 4;
constexpr int kPopupMenuShortcutGap = 40;
constexpr int kPopupMenuHoverInset = 4;
constexpr int kPopupMenuHoverRadius = 5;

/* An open menu and the GDI objects its rows are drawn with. The rows stay
 * put once built: each menu item carries its row's address. */
struct PopupMenu {
    HMENU handle = nullptr;
    /* Both null when the system draws the rows. */
    HFONT font = nullptr;
    HBRUSH background = nullptr;
    PopupMenuLook look;
    std::vector<PopupMenuRow> rows;

    PopupMenu() = default;
    ~PopupMenu() {
        if (handle) DestroyMenu(handle);
        if (font) DeleteObject(font);
        if (background) DeleteObject(background);
    }
    PopupMenu(const PopupMenu &) = delete;
    PopupMenu &operator=(const PopupMenu &) = delete;
};

/* The look for a menu opening at `point`. The DPI is that monitor's, which
 * need not be the owner window's: the tray's is hidden and never moves. */
static PopupMenuLook popupMenuLookAt(POINT point) {
    PopupMenuLook look;
    look.dpi = dpiForMonitor(MonitorFromPoint(point, MONITOR_DEFAULTTONEAREST));
    look.dark = windowsAppsUseDarkTheme();
    look.high_contrast = highContrastEnabled();
    return look;
}

static const PopupMenuColors &popupMenuColors(const PopupMenuLook &look) {
    return look.dark ? kPopupMenuDark : kPopupMenuLight;
}

static COLORREF greyLevel(BYTE level) {
    return RGB(level, level, level);
}

/* The system menu font at `dpi`. SystemParametersInfoForDpi is Windows 10
 * 1607+, resolved dynamically; without it the font comes at the system DPI
 * and is scaled here. */
static HFONT createPopupMenuFont(UINT dpi) {
    using SystemParametersInfoForDpiFn = BOOL(WINAPI *)(UINT, UINT, PVOID, UINT, UINT);
    static SystemParametersInfoForDpiFn info_for_dpi = reinterpret_cast<SystemParametersInfoForDpiFn>(
        reinterpret_cast<void *>(GetProcAddress(GetModuleHandleW(L"user32.dll"), "SystemParametersInfoForDpi")));
    NONCLIENTMETRICSW metrics = {};
    metrics.cbSize = sizeof(metrics);
    if (!info_for_dpi || !info_for_dpi(SPI_GETNONCLIENTMETRICS, sizeof(metrics), &metrics, 0, dpi)) {
        if (!SystemParametersInfoW(SPI_GETNONCLIENTMETRICS, sizeof(metrics), &metrics, 0)) return nullptr;
        metrics.lfMenuFont.lfHeight = MulDiv(metrics.lfMenuFont.lfHeight, static_cast<int>(dpi), static_cast<int>(systemDpi()));
    }
    return CreateFontIndirectW(&metrics.lfMenuFont);
}

static std::wstring popupMenuRowLabel(const PopupMenuRow &row) {
    return row.text.substr(0, row.text.find(L'\t'));
}

static std::wstring popupMenuRowShortcut(const PopupMenuRow &row) {
    const size_t tab = row.text.find(L'\t');
    return tab == std::wstring::npos ? std::wstring() : row.text.substr(tab + 1);
}

static void measurePopupMenuRows(PopupMenu &menu) {
    const auto scaled = [&](int value) { return MulDiv(value, static_cast<int>(menu.look.dpi), 96); };
    HDC dc = GetDC(nullptr);
    HGDIOBJ previous_font = SelectObject(dc, menu.font);
    const auto textSize = [&](const std::wstring &text) {
        RECT rect = {};
        DrawTextW(dc, text.c_str(), static_cast<int>(text.size()), &rect, DT_SINGLELINE | DT_CALCRECT);
        return SIZE{ rect.right, rect.bottom };
    };
    for (PopupMenuRow &row : menu.rows) {
        if (row.separator) {
            row.size = { scaled(kPopupMenuMinWidth), scaled(kPopupMenuSeparatorHeight) };
            continue;
        }
        const SIZE label = textSize(popupMenuRowLabel(row));
        const std::wstring shortcut = popupMenuRowShortcut(row);
        LONG width = label.cx + 2 * scaled(kPopupMenuTextInset);
        if (!shortcut.empty()) width += scaled(kPopupMenuShortcutGap) + textSize(shortcut).cx;
        /* A menu font enlarged in the system's settings grows the row. */
        row.size.cx = std::max<LONG>(width, scaled(kPopupMenuMinWidth));
        row.size.cy = std::max<LONG>(label.cy + 2 * scaled(kPopupMenuTextPadding), scaled(kPopupMenuRowHeight));
    }
    SelectObject(dc, previous_font);
    ReleaseDC(nullptr, dc);
}

static std::unique_ptr<PopupMenu> buildPopupMenu(std::vector<PopupMenuRow> rows, const PopupMenuLook &look) {
    auto menu = std::make_unique<PopupMenu>();
    menu->handle = CreatePopupMenu();
    if (!menu->handle) return nullptr;
    menu->look = look;
    menu->rows = std::move(rows);
    if (!look.high_contrast) {
        menu->font = createPopupMenuFont(look.dpi);
        menu->background = CreateSolidBrush(greyLevel(popupMenuColors(look).background));
    }
    const bool drawn = menu->font && menu->background;
    if (drawn) {
        measurePopupMenuRows(*menu);
        MENUINFO info = {};
        info.cbSize = sizeof(info);
        info.fMask = MIM_BACKGROUND | MIM_STYLE;
        info.dwStyle = MNS_NOCHECK;
        info.hbrBack = menu->background;
        SetMenuInfo(menu->handle, &info);
    }
    for (const PopupMenuRow &row : menu->rows) {
        const BOOL appended = row.separator
            ? AppendMenuW(menu->handle, MF_SEPARATOR, 0, nullptr)
            : AppendMenuW(menu->handle, row.enabled ? MF_STRING : MF_STRING | MF_GRAYED, row.command_id, row.text.c_str());
        if (!appended || !drawn) continue;
        MENUITEMINFOW item = {};
        item.cbSize = sizeof(item);
        item.fMask = MIIM_FTYPE | MIIM_DATA;
        item.fType = row.separator ? MFT_OWNERDRAW | MFT_SEPARATOR : MFT_OWNERDRAW;
        item.dwItemData = reinterpret_cast<ULONG_PTR>(&row);
        SetMenuItemInfoW(menu->handle, static_cast<UINT>(GetMenuItemCount(menu->handle) - 1), TRUE, &item);
    }
    return menu;
}

/* GDI draws rounded corners jagged, so blend each corner pixel by the
 * share of it the rounded shape covers. */
static void fillRoundedRect(HDC dc, const RECT &rect, int radius, BYTE fill, BYTE behind) {
    SetDCBrushColor(dc, greyLevel(fill));
    FillRect(dc, &rect, static_cast<HBRUSH>(GetStockObject(DC_BRUSH)));
    for (int y = 0; y < radius; ++y) {
        for (int x = 0; x < radius; ++x) {
            const double distance = std::hypot(radius - x - 0.5, radius - y - 0.5);
            const double covered = std::clamp(radius + 0.5 - distance, 0.0, 1.0);
            if (covered >= 1.0) continue;
            const COLORREF color = greyLevel(static_cast<BYTE>(std::lround(behind + (fill - behind) * covered)));
            SetPixelV(dc, rect.left + x, rect.top + y, color);
            SetPixelV(dc, rect.right - 1 - x, rect.top + y, color);
            SetPixelV(dc, rect.left + x, rect.bottom - 1 - y, color);
            SetPixelV(dc, rect.right - 1 - x, rect.bottom - 1 - y, color);
        }
    }
}

static void drawPopupMenuRow(const PopupMenu &menu, const PopupMenuRow &row, const DRAWITEMSTRUCT &draw) {
    const PopupMenuColors &colors = popupMenuColors(menu.look);
    const auto scaled = [&](int value) { return MulDiv(value, static_cast<int>(menu.look.dpi), 96); };
    HDC dc = draw.hDC;
    const int saved = SaveDC(dc);
    const RECT &bounds = draw.rcItem;
    FillRect(dc, &bounds, menu.background);
    if (row.separator) {
        RECT line = bounds;
        InflateRect(&line, -scaled(kPopupMenuHoverInset), 0);
        line.top += (bounds.bottom - bounds.top - scaled(1)) / 2;
        line.bottom = line.top + scaled(1);
        SetDCBrushColor(dc, greyLevel(colors.separator));
        FillRect(dc, &line, static_cast<HBRUSH>(GetStockObject(DC_BRUSH)));
    } else {
        if (row.enabled && (draw.itemState & ODS_SELECTED)) {
            RECT hover = bounds;
            InflateRect(&hover, -scaled(kPopupMenuHoverInset), -scaled(1));
            fillRoundedRect(dc, hover, scaled(kPopupMenuHoverRadius), colors.hover, colors.background);
        }
        RECT text = bounds;
        InflateRect(&text, -scaled(kPopupMenuTextInset), 0);
        const std::wstring label = popupMenuRowLabel(row);
        const std::wstring shortcut = popupMenuRowShortcut(row);
        const UINT format = DT_SINGLELINE | DT_VCENTER | (draw.itemState & ODS_NOACCEL ? DT_HIDEPREFIX : 0);
        SelectObject(dc, menu.font);
        SetBkMode(dc, TRANSPARENT);
        SetTextColor(dc, greyLevel(row.enabled ? colors.text : colors.disabled));
        DrawTextW(dc, label.c_str(), static_cast<int>(label.size()), &text, format);
        if (row.enabled) SetTextColor(dc, greyLevel(colors.shortcut));
        DrawTextW(dc, shortcut.c_str(), static_cast<int>(shortcut.size()), &text, format | DT_RIGHT);
    }
    RestoreDC(dc, saved);
}

/* WM_MEASUREITEM and WM_DRAWITEM for the open menu's rows, from the window
 * procedure of the window that owns it. False for anyone else's item. */
static bool answerPopupMenuOwnerDraw(Host *host, UINT message, LPARAM lparam) {
    if (!host || !host->popup_menu || !lparam) return false;
    const PopupMenu &menu = *host->popup_menu;
    const auto rowFor = [&](ULONG_PTR item_data) -> const PopupMenuRow * {
        for (const PopupMenuRow &row : menu.rows) {
            if (reinterpret_cast<ULONG_PTR>(&row) == item_data) return &row;
        }
        return nullptr;
    };
    if (message == WM_MEASUREITEM) {
        auto *measure = reinterpret_cast<MEASUREITEMSTRUCT *>(lparam);
        const PopupMenuRow *row = measure->CtlType == ODT_MENU ? rowFor(measure->itemData) : nullptr;
        if (!row) return false;
        measure->itemWidth = static_cast<UINT>(row->size.cx);
        measure->itemHeight = static_cast<UINT>(row->size.cy);
        return true;
    }
    if (message == WM_DRAWITEM) {
        const auto *draw = reinterpret_cast<const DRAWITEMSTRUCT *>(lparam);
        const PopupMenuRow *row = draw->CtlType == ODT_MENU ? rowFor(draw->itemData) : nullptr;
        if (!row) return false;
        drawPopupMenuRow(menu, *row, *draw);
        return true;
    }
    return false;
}

/* Run the menu at `point` until the user picks or dismisses, free it, and
 * return the picked command id or 0. The system allows one open menu per
 * thread: a request while another is open returns 0 at once, so the outer
 * menu is put back. */
static UINT trackPopupMenu(Host *host, HWND owner, std::unique_ptr<PopupMenu> menu, POINT point) {
    const PopupMenu *already_open = host->popup_menu;
    host->popup_menu = menu.get();
    const UINT command_id = TrackPopupMenu(menu->handle, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON, point.x, point.y, 0, owner, nullptr);
    host->popup_menu = already_open;
    return command_id;
}

/* Open the tray menu from the tray window, at `anchor`: the icon's
 * position as the shell reports it, which also places a menu opened from
 * the keyboard at the icon rather than at the mouse. */
static void showTrayMenu(Host *host, HWND hwnd, POINT anchor) {
    if (!host || !host->tray_active || !hwnd) return;
    emitStatusCommand(host, host->tray_open_command);
    // The open hook may synchronously rebuild or remove the tray.
    if (!host->tray_active || host->tray_items.empty()) return;
    // TrackPopupMenu owns a nested message loop. Timers and posted wakes can
    // rebuild host->tray_items while this menu is open, so retain the exact
    // command-id -> stable item-id mapping represented by the visible rows.
    const std::vector<TrayItem> displayed_items = host->tray_items;
    std::vector<PopupMenuRow> rows;
    for (const TrayItem &item : displayed_items) {
        std::string display_label = item.label;
        if (!item.detail.empty()) display_label += " — " + item.detail;
        display_label += shortcutSuffix(item.key, item.modifiers);
        rows.push_back({ item.command_id, widen(display_label), item.enabled, item.separator });
    }
    std::unique_ptr<PopupMenu> menu = buildPopupMenu(std::move(rows), popupMenuLookAt(anchor));
    if (!menu) return;
    /* TrackPopupMenu needs its owner in the foreground. The owner is the
     * hidden tray window, so hand the foreground back afterwards to the
     * app window that had it (the activation above may just have shown
     * it); otherwise that window stays inactive and keystrokes go to the
     * hidden window. */
    HWND previous = GetForegroundWindow();
    SetForegroundWindow(hwnd);
    const UINT command_id = trackPopupMenu(host, hwnd, std::move(menu), anchor);
    if (previous && previous != hwnd && windowForHwnd(host, previous) && IsWindowVisible(previous)) SetForegroundWindow(previous);
    if (command_id != 0) emitTrayActionForCommandId(host, displayed_items, command_id);
    PostMessageW(hwnd, WM_NULL, 0, 0);
}

/* Resolve a keydown against the app's shortcuts, then its menu and tray
 * key equivalents. True when a binding claims the key; `out` then holds
 * the event to emit. */
static bool matchShortcutForWindow(Host *host, const Window *window, WPARAM wparam, ShortcutMatch *out) {
    if (!host || (host->shortcuts.empty() && host->menus.empty() && host->tray_items.empty())) return false;
    if (!window) return false;
    std::string key = shortcutKeyFromWParam(wparam);
    if (key.empty()) return false;
    bool uses_implicit_shift = keyDown(VK_SHIFT) && shortcutKeyCanUseImplicitShift(key);
    const int pass_count = uses_implicit_shift ? 2 : 1;
    for (int pass = 0; pass < pass_count; ++pass) {
        bool allow_implicit_shift = pass == 1;
        for (const Shortcut &shortcut : host->shortcuts) {
            if (shortcut.key != key) continue;
            if (!shortcutModifiersMatch(shortcut.modifiers, allow_implicit_shift)) continue;
            out->kind = kShortcut;
            out->window_id = window->id;
            out->shortcut_id = shortcut.id;
            out->key = shortcut.key;
            out->modifiers = shortcut.modifiers;
            return true;
        }
        /* Menu accelerators dispatch from the same keydown path: a menu
         * item's key+modifiers is a keyboard binding whose event is the
         * item's menu command, exactly as if the item were clicked. The
         * other platforms get this from their menu systems (AppKit key
         * equivalents, GTK accels); here the message loop is that system. */
        for (const Menu &menu : host->menus) {
            for (const MenuItem &item : menu.items) {
                if (item.separator || !item.enabled || item.key.empty()) continue;
                if (item.key != key) continue;
                if (!shortcutModifiersMatch(item.modifiers, allow_implicit_shift)) continue;
                out->kind = kMenuCommand;
                out->window_id = window->id;
                out->command = item.command;
                return true;
            }
        }
        // Status-menu key equivalents share the focused-window key path on
        // Windows. AppKit gets this behavior from NSMenu; Win32 popup menus
        // need the binding dispatched explicitly.
        for (const TrayItem &item : host->tray_items) {
            if (item.separator || !item.enabled || item.key.empty()) continue;
            if (item.key != key) continue;
            if (!shortcutModifiersMatch(item.modifiers, allow_implicit_shift)) continue;
            out->kind = kTrayAction;
            out->window_id = window->id;
            out->tray_item_id = item.id;
            /* A tray binding claims the key only while someone listens. */
            return host->callback != nullptr;
        }
    }
    return false;
}

static void emitShortcutMatch(Host *host, const ShortcutMatch &match) {
    if (!host || !host->callback) return;
    WindowsEvent event = {};
    event.kind = match.kind;
    if (match.kind == kShortcut) {
        event.window_id = match.window_id;
        event.shortcut_id = match.shortcut_id.c_str();
        event.shortcut_id_len = match.shortcut_id.size();
        event.shortcut_key = match.key.c_str();
        event.shortcut_key_len = match.key.size();
        event.shortcut_modifiers = match.modifiers;
    } else if (match.kind == kMenuCommand) {
        event.window_id = match.window_id;
        event.command_name = match.command.c_str();
        event.command_name_len = match.command.size();
    } else {
        event.tray_item_id = match.tray_item_id;
    }
    host->callback(host->callback_context, &event);
}

static bool emitShortcutForWindow(Host *host, const Window *window, WPARAM wparam) {
    ShortcutMatch match;
    if (!matchShortcutForWindow(host, window, wparam, &match)) return false;
    emitShortcutMatch(host, match);
    return true;
}

static bool emitShortcutForHwnd(Host *host, HWND hwnd, WPARAM wparam) {
    return emitShortcutForWindow(host, windowForHwnd(host, hwnd), wparam);
}

/* Marks a runtime dispatch on the stack for its duration. */
struct RuntimeDispatchScope {
    Host *host;
    explicit RuntimeDispatchScope(Host *host_in) : host(host_in) { host->runtime_dispatch_depth += 1; }
    ~RuntimeDispatchScope() { host->runtime_dispatch_depth -= 1; }
    RuntimeDispatchScope(const RuntimeDispatchScope &) = delete;
    RuntimeDispatchScope &operator=(const RuntimeDispatchScope &) = delete;
};

/* host->callback while the loop runs: every event the host emits enters
 * the runtime here. Once the shutdown is handed over, nothing else
 * reaches the app, as on macOS and Linux: an event raised by the stop
 * hook's own work, or by a dialog closing while a session end unwinds a
 * dispatch, would queue behind the shutdown and arrive after the hook. */
static void dispatchEventToRuntime(void *context, const WindowsEvent *event) {
    Host *host = static_cast<Host *>(context);
    if (host->shutdown_delivered && event->kind != kShutdown) return;
    RuntimeDispatchScope scope(host);
    host->runtime_callback(host->runtime_context, event);
}

/* Marks a WebView2 callback on the stack for its duration. */
struct WebViewCallbackScope {
    Host *host;
    explicit WebViewCallbackScope(Host *host_in) : host(host_in) { host->webview_callback_depth += 1; }
    ~WebViewCallbackScope() { host->webview_callback_depth -= 1; }
    WebViewCallbackScope(const WebViewCallbackScope &) = delete;
    WebViewCallbackScope &operator=(const WebViewCallbackScope &) = delete;
};

/* Called from WebView2 callbacks: queue the event and make sure a
 * delivery is posted to the loop window. */
static void queueWebViewEvent(Host *host, DeferredWebViewEvent event) {
    host->webview_events.push_back(std::move(event));
    if (host->webview_events_posted) return;
    HWND target = loopWindow(host);
    host->webview_events_posted = target && PostMessageW(target, kDeliverWebViewEventsMessage, 0, 0);
}

static void cancelViewResources(Host *host, ChildWebView &view) {
    if (host->resources) host->resources->cancel(host->resources, &view, nullptr);
}

static void loseChildWebViewEngine(Host *host, ChildWebView &webview);
static void relaunchChildWebView(Host *host, const std::string &key);

static bool holdsWebViewEngine(const ChildWebView &webview) {
#if NATIVE_SDK_HAS_WEBVIEW2
    return webview.controller != nullptr;
#else
    (void)webview;
    return false;
#endif
}

/* Opens a page's external link in the system browser; a test replaces it
 * to see the URL without starting a browser. */
static void shellOpenExternalUrl(const std::wstring &url) {
    ShellExecuteW(nullptr, L"open", url.c_str(), nullptr, nullptr, SW_SHOWNORMAL);
}
using OpenExternalUrlFn = void (*)(const std::wstring &);
OpenExternalUrlFn g_open_external_url = shellOpenExternalUrl;

static DeferredWebViewEvent navigationSnapshot(const std::string &key, const ChildWebView &view) {
    DeferredWebViewEvent event;
    event.kind = DeferredWebViewEvent::Kind::Navigation;
    event.window_id = view.window_id;
    event.view_key = key;
    event.label = view.label;
    event.generation = view.engine_generation;
    event.webview_url = view.reported_url;
    event.can_go_back = view.reported_back;
    event.can_go_forward = view.reported_forward;
    event.webview_loading = view.loading_navigation != 0;
    event.webview_title = view.reported_title;
    event.webview_error_reason = view.load_error;
    event.webview_error_url = view.failed_url;
    return event;
}

static void deliverWebViewEvent(Host *host, const DeferredWebViewEvent &event) {
    switch (event.kind) {
        case DeferredWebViewEvent::Kind::ProcessGone: {
            /* An exit of an engine the view has since closed or replaced
             * has nothing left to report, and neither has one already
             * reported lost: a browser exit raises both ProcessFailed and
             * BrowserProcessExited, and whichever arrives first reports it.
             * A failed launch has dropped the controller already and still
             * reports. A browser exit closed the view's controller: drop it
             * here, outside its callbacks, before the app hears of it and
             * can ask for a reload. */
            auto view = host->webviews.find(event.view_key);
            if (view == host->webviews.end() || view->second.engine_generation != event.generation) return;
            if (!event.failed_launch && !holdsWebViewEngine(view->second)) return;
            if (event.process == kWebViewProcessBrowser) {
                endViewDownloads(host, view->second.window_id, view->second.label, kWebViewDownloadFailed);
                loseChildWebViewEngine(host, view->second);
            } else {
                cancelViewResources(host, view->second);
            }
            if (!host->callback) return;
            if (view->second.loading_navigation) {
                view->second.loading_navigation = view->second.pending_navigation = 0;
                deliverWebViewEvent(host, navigationSnapshot(event.view_key, view->second));
            }
            WindowsEvent gone = {};
            gone.kind = kWebViewProcessGone;
            gone.window_id = event.window_id;
            gone.view_label = event.label.c_str();
            gone.view_label_len = event.label.size();
            gone.timestamp_ns = event.timestamp_ns;
            gone.process_gone_process = event.process;
            gone.process_gone_reason = event.reason;
            gone.has_process_code = event.has_process_code ? 1 : 0;
            gone.process_code = event.process_code;
            host->callback(host->callback_context, &gone);
            return;
        }
        case DeferredWebViewEvent::Kind::BrowserReleased: {
            auto view = host->webviews.find(event.view_key);
            if (view == host->webviews.end() || view->second.engine_generation != event.generation) return;
            view->second.browser_released = true;
            /* An environment can start a new browser process after its old
             * one exits; a controller already hosted by the new one stays. */
            const uint32_t hosting_pid = view->second.browser_pid;
            const bool hosted_here = hosting_pid == 0 || event.browser_pid == 0 || hosting_pid == event.browser_pid;
            if (holdsWebViewEngine(view->second) && hosted_here) {
                /* The browser process that hosted this view's controller is
                 * gone, so the controller is too, whatever the exit kind.
                 * WebView2 raises no ProcessFailed for a browser that shuts
                 * down normally, which it does once every controller of its
                 * environments is closed, including one it closed on its
                 * own. Report the loss here; a ProcessFailed for the same
                 * engine that follows finds no controller and is dropped. */
                DeferredWebViewEvent gone;
                gone.kind = DeferredWebViewEvent::Kind::ProcessGone;
                gone.window_id = view->second.window_id;
                gone.view_key = event.view_key;
                gone.label = view->second.label;
                gone.generation = event.generation;
                gone.process = kWebViewProcessBrowser;
                gone.reason = event.reason;
                gone.timestamp_ns = event.timestamp_ns;
                deliverWebViewEvent(host, gone);
                return;
            }
            if (view->second.relaunch_requested) relaunchChildWebView(host, event.view_key);
            return;
        }
        case DeferredWebViewEvent::Kind::Bridge: {
            /* Delivered even if the view closed after sending it: the
             * page sent the message while it was live, and a reply to a
             * view that is gone is dropped where it is sent. None goes
             * to an app whose shutdown was handed over. */
            if (!host->bridge_callback || host->shutdown_delivered) return;
            RuntimeDispatchScope scope(host);
            host->bridge_callback(
                host->bridge_context,
                event.window_id,
                event.label.c_str(),
                event.label.size(),
                event.message.c_str(),
                event.message.size(),
                event.origin.c_str(),
                event.origin.size());
            return;
        }
        case DeferredWebViewEvent::Kind::Focus: {
            /* Focus is state, not input: a view that is gone by now has
             * nothing to report. */
            auto view = host->webviews.find(event.view_key);
            if (!host->callback || view == host->webviews.end() || !view->second.visible) return;
            WindowsEvent focused = {};
            focused.kind = kViewFocused;
            focused.window_id = event.window_id;
            focused.view_label = event.label.c_str();
            focused.view_label_len = event.label.size();
            host->callback(host->callback_context, &focused);
            return;
        }
        case DeferredWebViewEvent::Kind::Shortcut:
            emitShortcutMatch(host, event.shortcut);
            return;
        case DeferredWebViewEvent::Kind::OpenExternal:
            /* The shell may show UI of its own (an app picker), which is
             * why this waits for the loop rather than running inside
             * NavigationStarting. */
            g_open_external_url(event.url);
            return;
        case DeferredWebViewEvent::Kind::Navigation:
        case DeferredWebViewEvent::Kind::NewWindow: {
            auto view = host->webviews.find(event.view_key);
            if (!host->callback || host->shutdown_delivered || view == host->webviews.end() ||
                view->second.engine_generation != event.generation) return;
            WindowsEvent detail = {};
            detail.kind = event.kind == DeferredWebViewEvent::Kind::Navigation ? kWebViewNavigation : kWebViewNewWindow;
            detail.window_id = event.window_id;
            detail.view_label = event.label.c_str();
            detail.view_label_len = event.label.size();
            detail.webview_url = event.webview_url.c_str();
            detail.webview_url_len = event.webview_url.size();
            detail.can_go_back = event.can_go_back;
            detail.can_go_forward = event.can_go_forward;
            detail.webview_loading = event.webview_loading;
            detail.webview_title = event.webview_title.c_str();
            detail.webview_title_len = event.webview_title.size();
            detail.webview_error_reason = event.webview_error_reason;
            detail.webview_error_url = event.webview_error_url.c_str();
            detail.webview_error_url_len = event.webview_error_url.size();
            host->callback(host->callback_context, &detail);
            return;
        }
        case DeferredWebViewEvent::Kind::Download: {
            /* Reported even after its view closed: the download goes on in
             * the browser process, and the app hears how it ended. */
            if (!host->callback) return;
            WindowsEvent download = {};
            download.kind = kWebViewDownload;
            download.window_id = event.window_id;
            download.view_label = event.label.c_str();
            download.view_label_len = event.label.size();
            download.download_id = event.download_id;
            download.download_state = event.download_state;
            download.download_url = event.download_url.c_str();
            download.download_url_len = event.download_url.size();
            download.download_path = event.download_path.c_str();
            download.download_path_len = event.download_path.size();
            host->callback(host->callback_context, &download);
            return;
        }
    }
}

/* Queue one step of a download for the app. */
[[maybe_unused]] static void reportDownload(Host *host, uint64_t id, uint64_t window_id, const std::string &label, int state, const std::string &url, const std::string &path) {
    DeferredWebViewEvent event;
    event.kind = DeferredWebViewEvent::Kind::Download;
    event.window_id = window_id;
    event.label = label;
    event.download_id = id;
    event.download_state = state;
    event.download_url = url;
    event.download_path = path;
    queueWebViewEvent(host, std::move(event));
}

/* The loop window's kDeliverWebViewEventsMessage. A delivery that starts
 * while another is running (the app is inside a modal loop it opened from
 * an earlier event) leaves the queue to that outer delivery, so the app
 * sees these events one at a time and in order. */
static void deliverWebViewEvents(Host *host) {
    host->webview_events_posted = false;
    if (host->delivering_webview_events) return;
    host->delivering_webview_events = true;
    while (!host->webview_events.empty()) {
        DeferredWebViewEvent event = std::move(host->webview_events.front());
        host->webview_events.pop_front();
        deliverWebViewEvent(host, event);
    }
    host->delivering_webview_events = false;
}

static std::string webViewKey(uint64_t window_id, const std::string &label) {
    return std::to_string(window_id) + ":" + label;
}

static std::string nativeViewKey(uint64_t window_id, const std::string &label) {
    return std::to_string(window_id) + ":" + label;
}

static int webViewCoord(double value) {
    return value > 0 ? (int)(value + 0.5) : 0;
}

static int webViewExtent(double value) {
    return value > 1 ? (int)(value + 0.5) : 1;
}

/* Explicit webview frames arrive from the runtime in LOGICAL points and
 * scale to physical pixels at the window's DPI, exactly like native view
 * frames. The auto-filling main webview is the one exception: its frame
 * is copied straight from the physical client rect (the top-level
 * WM_SIZE handler), so it passes through unscaled. */
static double webViewFrameScale(const ChildWebView &webview) {
    if (!webview.frame_explicit || !webview.hwnd) return 1.0;
    return (double)dpiForWindow(webview.hwnd) / 96.0;
}

static bool validChildWebViewFrame(double x, double y, double width, double height) {
    return x >= 0 && y >= 0 && width > 0 && height > 0;
}

static constexpr int nativeViewCoord(double value) {
    return value > 0 ? (int)(value + 0.5) : 0;
}

/* Compile-time proof of the accumulate-then-round frame policy (see
 * nativeViewPhysicalFrame): rounding each nesting level separately drifts
 * from the round of the logical sum — parent x=10.4 plus child x=10.4 at
 * scale 1.5 is round(15.6) + round(15.6) = 32, one pixel right of the
 * true origin round(20.8 * 1.5) = 31 — and an independently rounded
 * extent opens the same one-pixel seam against an edge derived from the
 * accumulated logical coordinates: origin 10.2 with width 10.2 at scale
 * 1.5 ends at round(15.3) + round(15.3) = 30, but the true right edge is
 * round(20.4 * 1.5) = 31. */
static_assert(nativeViewCoord(10.4 * 1.5) + nativeViewCoord(10.4 * 1.5) == 32 && nativeViewCoord((10.4 + 10.4) * 1.5) == 31,
    "per-level rounding must drift so the accumulate-then-round policy is load-bearing");
static_assert(nativeViewCoord(10.2 * 1.5) + nativeViewCoord(10.2 * 1.5) == 30 && nativeViewCoord((10.2 + 10.2) * 1.5) == 31,
    "independently rounded extents must open seams that edge-derived extents close");

/* A scaled window CONTENT extent rounded to whole physical pixels — the
 * same round-once policy as native view frames (see
 * nativeViewPhysicalFrame). Truncating instead would land fractional-DPI
 * windows one physical pixel short of the request: logical 726 at 125%
 * is 907.5 physical, which must become 908, not 907. Every conversion of
 * a scaled content size to a physical extent goes through here so the
 * standard-chrome and hidden-titlebar paths cannot drift apart. */
static constexpr LONG physicalContentExtent(double value) {
    return (LONG)(value + 0.5);
}

static_assert(physicalContentExtent(726 * 1.25) == 908 && (LONG)(726 * 1.25) == 907,
    "truncation must land a pixel short of the round so the rounding is load-bearing");

static bool validNativeViewFrame(double x, double y, double width, double height) {
    return x >= 0 && y >= 0 && width >= 0 && height >= 0;
}

static bool isNativeContainerKind(int kind) {
    return kind == kViewToolbar ||
        kind == kViewTitlebarAccessory ||
        kind == kViewSidebar ||
        kind == kViewStatusbar ||
        kind == kViewSplit ||
        kind == kViewStack ||
        kind == kViewSpacer;
}

static bool isSupportedNativeViewKind(int kind) {
    return isNativeContainerKind(kind) ||
        kind == kViewButton ||
        kind == kViewIconButton ||
        kind == kViewListItem ||
        kind == kViewCheckbox ||
        kind == kViewToggle ||
        kind == kViewSegmentedControl ||
        kind == kViewTextField ||
        kind == kViewSearchField ||
        kind == kViewLabel ||
        kind == kViewProgressIndicator ||
        kind == kViewGpuSurface;
}

static std::string nativeViewDisplayText(const NativeView &view) {
    if (!view.text.empty()) return view.text;
    if (!view.role.empty()) return view.role;
    return view.label;
}

static std::string nativeViewAccessibilityName(const NativeView &view) {
    if (!view.accessibility_label.empty()) return view.accessibility_label;
    if (!view.role.empty()) return view.role;
    return nativeViewDisplayText(view);
}

static std::vector<std::string> segmentedLabels(const std::string &text) {
    std::vector<std::string> labels;
    const std::string source = text.empty() ? "One|Two" : text;
    size_t start = 0;
    while (start <= source.size()) {
        size_t end = source.find('|', start);
        if (end == std::string::npos) end = source.size();
        size_t first = start;
        while (first < end && std::isspace(static_cast<unsigned char>(source[first]))) first++;
        size_t last = end;
        while (last > first && std::isspace(static_cast<unsigned char>(source[last - 1]))) last--;
        if (last > first) labels.push_back(source.substr(first, last - first));
        if (end == source.size()) break;
        start = end + 1;
    }
    if (labels.empty()) labels.push_back("Segment");
    return labels;
}

static void applySegmentedControlText(HWND hwnd, const std::string &text) {
    if (!hwnd) return;
    TabCtrl_DeleteAllItems(hwnd);
    std::vector<std::string> labels = segmentedLabels(text);
    for (size_t index = 0; index < labels.size(); index++) {
        std::wstring wide = widen(labels[index]);
        TCITEMW item = {};
        item.mask = TCIF_TEXT;
        item.pszText = const_cast<LPWSTR>(wide.c_str());
        TabCtrl_InsertItem(hwnd, static_cast<int>(index), &item);
    }
    TabCtrl_SetCurSel(hwnd, 0);
}

/* Scale for converting the runtime's LOGICAL view frames into physical
 * client pixels: the owning top-level window's DPI over 96. A
 * DPI-unaware process reports 96, so this is 1.0 there and view frames
 * pass through unchanged. */
static double nativeViewFrameScale(Host *host, const NativeView &view) {
    if (!host) return 1.0;
    auto window = host->windows.find(view.window_id);
    if (window == host->windows.end() || !window->second.hwnd) return 1.0;
    return (double)dpiForWindow(window->second.hwnd) / 96.0;
}

/* Absolute LOGICAL origin of a view: its own frame origin plus every
 * ancestor's, summed before any scaling or rounding. */
static void nativeViewLogicalOrigin(Host *host, const NativeView &view, double *logical_x, double *logical_y) {
    *logical_x = view.x;
    *logical_y = view.y;
    if (!host || view.parent.empty()) return;
    auto parent = host->native_views.find(nativeViewKey(view.window_id, view.parent));
    while (parent != host->native_views.end()) {
        *logical_x += parent->second.x;
        *logical_y += parent->second.y;
        if (parent->second.parent.empty()) break;
        parent = host->native_views.find(nativeViewKey(parent->second.window_id, parent->second.parent));
    }
}

/* Physical frame policy: every physical EDGE is the once-rounded product
 * of an ACCUMULATED logical coordinate and the window scale. Accumulating
 * before rounding matters because the sum of per-level rounds drifts from
 * the round of the sum at fractional scales (and at fractional logical
 * coordinates even at scale 1.0) — see the static_asserts beside
 * nativeViewCoord for the numeric proof. Width and height fall out as
 * edge differences (right = round((logical_x + width) * scale)) rather
 * than independently rounded extents, so frames that abut logically —
 * a sibling starting where the previous one ends, a child flush against
 * its parent's edge — land on the same physical pixel column with no
 * one-pixel gap or overlap at any scale. */
static RECT nativeViewPhysicalFrame(Host *host, const NativeView &view, double scale) {
    double logical_x = 0;
    double logical_y = 0;
    nativeViewLogicalOrigin(host, view, &logical_x, &logical_y);
    RECT frame = {};
    frame.left = nativeViewCoord(logical_x * scale);
    frame.top = nativeViewCoord(logical_y * scale);
    frame.right = nativeViewCoord((logical_x + view.width) * scale);
    frame.bottom = nativeViewCoord((logical_y + view.height) * scale);
    return frame;
}

static void applyNativeViewText(NativeView &view, const std::string &text) {
    if (!view.hwnd) return;
    std::wstring wide = widen(text);
    switch (view.kind) {
        case kViewTextField:
        case kViewSearchField:
            SendMessageW(view.hwnd, EM_SETCUEBANNER, TRUE, reinterpret_cast<LPARAM>(wide.c_str()));
            break;
        case kViewSegmentedControl:
            applySegmentedControlText(view.hwnd, text);
            break;
        case kViewProgressIndicator:
        case kViewSpacer:
        case kViewToolbar:
        case kViewTitlebarAccessory:
        case kViewSidebar:
        case kViewStatusbar:
        case kViewGpuSurface:
            break;
        default:
            SetWindowTextW(view.hwnd, wide.c_str());
            break;
    }
}

static void applyNativeViewAccessibility(NativeView &view) {
    if (!view.hwnd) return;
    std::wstring name = widen(nativeViewAccessibilityName(view));
    bool uninitialize = false;
    initializeCom(&uninitialize);
    IAccPropServices *services = nullptr;
    HRESULT hr = CoCreateInstance(kNativeSdkCLSID_AccPropServices, nullptr, CLSCTX_SERVER, IID_IAccPropServices, reinterpret_cast<void **>(&services));
    if (SUCCEEDED(hr) && services) {
        services->SetHwndPropStr(view.hwnd, OBJID_CLIENT, CHILDID_SELF, kNativeSdkPROPID_ACC_NAME, name.c_str());
        services->Release();
    }
    finishCom(uninitialize);
}

static void applyNativeViewFrame(Host *host, NativeView &view) {
    if (!view.hwnd) return;
    const double scale = nativeViewFrameScale(host, view);
    RECT frame = nativeViewPhysicalFrame(host, view, scale);
    MoveWindow(view.hwnd, frame.left, frame.top, frame.right - frame.left, frame.bottom - frame.top, TRUE);
}

static void applyNativeViewState(NativeView &view, bool update_text, const std::string &text) {
    if (!view.hwnd) return;
    ShowWindow(view.hwnd, view.visible ? SW_SHOW : SW_HIDE);
    EnableWindow(view.hwnd, view.enabled ? TRUE : FALSE);
    if (update_text) applyNativeViewText(view, text);
    applyNativeViewAccessibility(view);
}

static void syncTopResizeStrip(Host *host, uint64_t window_id);

static void reorderWindowChildren(Host *host, uint64_t window_id) {
    if (!host) return;
    struct LayerItem {
        HWND hwnd;
        int layer;
        uint64_t order;
    };
    std::vector<LayerItem> items;
    for (auto &entry : host->webviews) {
        ChildWebView &webview = entry.second;
        if (webview.window_id == window_id && webview.hwnd) {
            items.push_back({ webview.hwnd, webview.layer, webview.creation_order });
        }
    }
    for (auto &entry : host->native_views) {
        NativeView &view = entry.second;
        if (view.window_id == window_id && view.hwnd) {
            items.push_back({ view.hwnd, view.layer, view.creation_order });
        }
    }
    std::sort(items.begin(), items.end(), [](const LayerItem &a, const LayerItem &b) {
        if (a.layer != b.layer) return a.layer < b.layer;
        return a.order < b.order;
    });
    for (const LayerItem &item : items) {
        SetWindowPos(item.hwnd, HWND_TOP, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    }
    /* Content layers never rise above the window's own resize band. */
    syncTopResizeStrip(host, window_id);
}

static bool emitNativeCommandForHwnd(Host *host, HWND hwnd, UINT notification_code) {
    if (!host || !host->callback || !hwnd) return false;
    for (auto &entry : host->native_views) {
        NativeView &view = entry.second;
        if (view.hwnd != hwnd || view.command.empty()) continue;
        const bool button_like = view.kind == kViewButton || view.kind == kViewIconButton || view.kind == kViewListItem || view.kind == kViewCheckbox || view.kind == kViewToggle;
        const bool segmented = view.kind == kViewSegmentedControl;
        if ((button_like && notification_code != BN_CLICKED) || (segmented && notification_code != TCN_SELCHANGE) || (!button_like && !segmented)) return false;
        WindowsEvent event = {};
        event.kind = kNativeCommand;
        event.window_id = view.window_id;
        event.command_name = view.command.c_str();
        event.command_name_len = view.command.size();
        event.view_label = view.label.c_str();
        event.view_label_len = view.label.size();
        host->callback(host->callback_context, &event);
        return true;
    }
    return false;
}

static void applyNativeChildFrames(Host *host, uint64_t window_id, const std::string &parent_label) {
    if (!host) return;
    for (auto &entry : host->native_views) {
        NativeView &view = entry.second;
        if (view.window_id == window_id && view.parent == parent_label) {
            applyNativeViewFrame(host, view);
            applyNativeChildFrames(host, window_id, view.label);
        }
    }
}

static void destroyNativeViewAndChildren(Host *host, const std::string &key) {
    if (!host) return;
    auto found = host->native_views.find(key);
    if (found == host->native_views.end()) return;
    uint64_t window_id = found->second.window_id;
    std::string label = found->second.label;
    std::vector<std::string> children;
    for (const auto &entry : host->native_views) {
        if (entry.second.window_id == window_id && entry.second.parent == label) children.push_back(entry.first);
    }
    for (const std::string &child : children) destroyNativeViewAndChildren(host, child);
    if (found->second.hwnd) DestroyWindow(found->second.hwnd);
    host->native_views.erase(found);
    gpuSurfaceRefreshFrameWakeTimer(host);
}

static void destroyNativeViewsForWindow(Host *host, uint64_t window_id) {
    if (!host) return;
    std::vector<std::string> keys;
    for (const auto &entry : host->native_views) {
        if (entry.second.window_id == window_id) keys.push_back(entry.first);
    }
    for (const std::string &key : keys) destroyNativeViewAndChildren(host, key);
}

/* ---------------------------------------------------------------- gpu surface
 *
 * A gpu_surface view is a plain Win32 child HWND with a retained hardware
 * Direct2D presenter. The normal path decodes compact binary draw packets,
 * patches a compatible GPU bitmap inside the packet's dirty regions, and
 * lets WM_PAINT copy that bitmap to the child target. Unrepresentable
 * commands, transparent layered top-level windows, and unavailable GPU
 * devices retain the exact reference-rendered pixel path; that fallback
 * swizzles and invalidates only the dirty device-pixel rows when its prior
 * buffer is still valid. Frame events are DEMAND-DRIVEN through one
 * scheduler per surface (the macOS host's design): runtime frame
 * requests and pixel presents each arm a single grid-anchored one-shot
 * emission, so an armed animation loop sees one
 * gpu_surface_frame per frame interval and an idle surface sees none.
 * Until the first present lands, a placeholder 16 ms WM_TIMER pump arms
 * the same scheduler (the runtime's install choreography rides the
 * first frame events), then removes itself. The scheduler's high-resolution
 * waitable deadline avoids WM_TIMER's ~10-16 ms quantization while the
 * grid-anchored clock still prevents drift.
 * gpu_surface_resize rides WM_SIZE/DPI changes plus each emission's
 * geometry sync. Mouse, wheel, and
 * key input map onto the same gpu_surface_input kinds the other hosts
 * emit; printable text arrives through WM_CHAR as text_input events while
 * WM_KEYDOWN carries only the key name, so nothing inserts twice.
 *
 * IME composition flows through WM_IME_COMPOSITION: GCS_COMPSTR preedit
 * updates become ime_set_composition events carrying the full preedit
 * text and a UTF-8 byte cursor (from GCS_CURSORPOS), an emptied preedit
 * or WM_IME_ENDCOMPOSITION with preedit still pending becomes
 * ime_cancel_composition, and GCS_RESULTSTR maps exactly like AppKit's
 * insertText / GTK's im-commit: a result equal to the pending preedit is
 * ime_commit_composition (the runtime already holds the text), anything
 * else cancels the composition first and inserts as a plain text_input.
 * WM_IME_COMPOSITION is fully handled (never forwarded to DefWindowProc)
 * so the IME does not synthesize duplicate WM_CHARs for the result
 * string, and WM_IME_SETCONTEXT drops ISC_SHOWUICOMPOSITIONWINDOW so the
 * canvas draws the preedit inline instead of the IME's floating window.
 */

constexpr int kGpuInputPointerDown = 0;
constexpr int kGpuInputPointerUp = 1;
constexpr int kGpuInputPointerMove = 2;
constexpr int kGpuInputPointerDrag = 3;
constexpr int kGpuInputScroll = 4;
constexpr int kGpuInputKeyDown = 5;
constexpr int kGpuInputKeyUp = 6;
constexpr int kGpuInputTextInput = 7;
constexpr int kGpuInputImeSetComposition = 8;
constexpr int kGpuInputImeCommitComposition = 9;
constexpr int kGpuInputImeCancelComposition = 10;
constexpr int kGpuInputPointerCancel = 11;
constexpr int kGpuInputDetentedScroll = 15;
constexpr uint64_t kGpuFrameIntervalNs = 16666667ull;
/* Pacing interval for logical frame completions while the top-level
 * window is MINIMIZED: a ~1 Hz heartbeat instead of the frame grid. A
 * minimized window's presents reach nothing (WM_PAINT never arrives for
 * an iconic window; the DIB blit is deferred to restore), so frame-grid
 * completions only make the engine rebuild its display list at 60 Hz
 * for pixels nobody can see — a minimized app playing audio would burn
 * a core forever. Stopping completions entirely would starve anything
 * riding the frame channel (on_frame interpolation, armed tweens) and
 * snap it on restore; the heartbeat keeps those models gently current
 * while event-driven truth (audio position, input) flows at its own
 * cadence. Two occlusion facts key the throttle: minimize (IsIconic on
 * the root window — the one signal Win32 reports reliably for this
 * GDI-presenting host) and the close_policy .hide hide (host-owned
 * bookkeeping: a policy-hidden window is SW_HIDE'd off the glass, and
 * the menu-bar app shape keeps it that way for days — full-rate frame
 * completions there are pure background CPU burn). A window fully
 * covered by OTHER windows has no dependable signal without a DXGI
 * presentation path, so covered-but-not-minimized windows keep full
 * cadence deliberately rather than guess. */
constexpr uint64_t kGpuOccludedHeartbeatNs = 1000000000ull;
/* Placeholder pump timer (repeating, retired by the first present). */
constexpr UINT_PTR kGpuFrameTimerId = 1;
/* The one-shot scheduled-emission timer (the single frame-event gate). */
constexpr UINT_PTR kGpuEmitTimerId = 2;

static uint64_t gpuTimestampNs() {
    static LARGE_INTEGER frequency = {};
    if (frequency.QuadPart == 0) QueryPerformanceFrequency(&frequency);
    if (frequency.QuadPart <= 0) return (uint64_t)GetTickCount64() * 1000000ull;
    LARGE_INTEGER counter = {};
    QueryPerformanceCounter(&counter);
    const uint64_t seconds = (uint64_t)(counter.QuadPart / frequency.QuadPart);
    const uint64_t remainder = (uint64_t)(counter.QuadPart % frequency.QuadPart);
    return seconds * 1000000000ull + remainder * 1000000000ull / (uint64_t)frequency.QuadPart;
}

/* Device scale for a gpu_surface child: the shared per-window DPI
 * resolution (dpiForWindow) over the 96-dpi baseline. In a DPI-unaware
 * process the resolved DPI is 96, so logical size == client pixels,
 * matching how the rest of this host treats coordinates. */
static double gpuSurfaceScale(HWND hwnd) {
    return hwnd ? (double)dpiForWindow(hwnd) / 96.0 : 1.0;
}

static NativeView *gpuSurfaceViewForHwnd(Host *host, HWND hwnd) {
    if (!host || !hwnd) return nullptr;
    for (auto &entry : host->native_views) {
        if (entry.second.hwnd == hwnd && entry.second.kind == kViewGpuSurface) return &entry.second;
    }
    return nullptr;
}

/* Present the pending app context menu — the tray menu's popup
 * discipline (SetForegroundWindow, TPM_RETURNCMD | TPM_NONOTIFY, the
 * WM_NULL post) applied to the runtime's declared items. Runs from the
 * kShowContextMenuMessage case in the window procedure, so it is on the
 * message-loop thread but on a FRESH loop turn, never nested inside the
 * input dispatch that requested it. TrackPopupMenu blocks in its own
 * modal message loop until the user picks or dismisses (the same shape
 * as the macOS host's popUpMenuPositioningItem nested tracking loop),
 * and TPM_RETURNCMD hands the selection back inline — the
 * kContextMenuAction event is emitted right after it returns, selection
 * or dismissal (menu_item_id 0) alike, exactly the payload the macOS
 * host emits so replay is shape-identical across platforms. */
static void showAppContextMenu(Host *host, HWND hwnd) {
    if (!host || !host->context_menu.active) return;
    PendingContextMenu request = std::move(host->context_menu);
    host->context_menu = PendingContextMenu{};
    /* The request's point is LOGICAL view-local (the exact coordinates
     * the gpu-surface input path reported the click in, which divides
     * physical client pixels by gpuSurfaceScale on the way out): invert
     * that scale against the presenting view's HWND — the gpu-surface
     * child when the label resolves, the top-level client area otherwise
     * — then map to screen for TrackPopupMenu. */
    HWND target = hwnd;
    if (!request.view_label.empty()) {
        auto view = host->native_views.find(nativeViewKey(request.window_id, request.view_label));
        if (view != host->native_views.end() && view->second.hwnd) target = view->second.hwnd;
    }
    const double scale = gpuSurfaceScale(target);
    POINT point = { (LONG)lround(request.x * scale), (LONG)lround(request.y * scale) };
    ClientToScreen(target, &point);
    std::vector<PopupMenuRow> rows;
    for (const PendingContextMenu::Item &item : request.items) {
        rows.push_back({ item.id, widen(item.label), item.enabled, item.separator });
    }
    std::unique_ptr<PopupMenu> menu = buildPopupMenu(std::move(rows), popupMenuLookAt(point));
    if (!menu) return;
    SetForegroundWindow(hwnd);
    const UINT command_id = trackPopupMenu(host, hwnd, std::move(menu), point);
    WindowsEvent event = {};
    event.kind = kContextMenuAction;
    event.window_id = request.window_id;
    event.view_label = request.view_label.c_str();
    event.view_label_len = request.view_label.size();
    event.timestamp_ns = gpuTimestampNs();
    event.widget_id = request.token;
    event.menu_item_id = command_id;
    if (host->callback) host->callback(host->callback_context, &event);
    PostMessageW(hwnd, WM_NULL, 0, 0);
}

/* ------------------------------------------------------------------------
 * Hidden-titlebar window chrome (the Win32 custom-frame pattern).
 *
 * `hidden_inset` / `hidden_inset_tall` windows keep WS_OVERLAPPEDWINDOW —
 * the full system frame, the DWM-drawn caption buttons, snap layouts —
 * and reclaim ONLY the caption band for the client through WM_NCCALCSIZE.
 * DwmExtendFrameIntoClientArea extends the DWM frame over the top band so
 * the system's min/max/close render there; the app's opaque pixels cover
 * everything in the band EXCEPT a hole punched over the button cluster
 * (GDI black = zero alpha in the redirection surface, where the extended
 * DWM frame shows through — the documented custom-frame compositing
 * contract). DwmDefWindowProc gets first claim on every message so the
 * buttons keep their hover/press visuals and Windows 11 offers snap
 * layouts from the maximize button; nothing here hand-draws chrome.
 * The DWM entry points resolve dynamically so hosts without dwmapi
 * (very old cores, bare Wine prefixes) degrade to a frameless-looking
 * band instead of failing to load. */

struct DwmApi {
    using ExtendFrameFn = HRESULT(WINAPI *)(HWND, const MARGINS *);
    using DefWindowProcFn = BOOL(WINAPI *)(HWND, UINT, WPARAM, LPARAM, LRESULT *);
    using SetWindowAttributeFn = HRESULT(WINAPI *)(HWND, DWORD, LPCVOID, DWORD);
    ExtendFrameFn extend_frame = nullptr;
    DefWindowProcFn def_window_proc = nullptr;
    SetWindowAttributeFn set_window_attribute = nullptr;
};

static const DwmApi &dwmApi() {
    static const DwmApi api = [] {
        DwmApi resolved;
        HMODULE dwm = LoadLibraryW(L"dwmapi.dll");
        if (dwm) {
            resolved.extend_frame = reinterpret_cast<DwmApi::ExtendFrameFn>(
                reinterpret_cast<void *>(GetProcAddress(dwm, "DwmExtendFrameIntoClientArea")));
            resolved.def_window_proc = reinterpret_cast<DwmApi::DefWindowProcFn>(
                reinterpret_cast<void *>(GetProcAddress(dwm, "DwmDefWindowProc")));
            resolved.set_window_attribute = reinterpret_cast<DwmApi::SetWindowAttributeFn>(
                reinterpret_cast<void *>(GetProcAddress(dwm, "DwmSetWindowAttribute")));
        }
        return resolved;
    }();
    return api;
}

/* Windows 11 window attributes, spelled numerically so older SDK headers
 * still compile; DwmSetWindowAttribute answers E_INVALIDARG (ignored) on
 * builds that predate them. */
constexpr DWORD kDwmwaUseImmersiveDarkMode = 20;
constexpr DWORD kDwmwaCaptionColor = 35;

static bool windowUsesHiddenTitlebar(const Window &window) {
    /* The hidden styles only (1, 2): they keep the system frame and the
     * DWM caption buttons and reclaim just the band. Chromeless (3) is
     * a different shape entirely — a caption-less popup with no DWM
     * caption machinery — and must stay out of every branch this
     * predicate gates. */
    return window.titlebar_style == 1 || window.titlebar_style == 2;
}

/* titlebar_style 3 = chromeless: NO OS chrome at all — no caption, no
 * caption buttons. The explicit opt-in for fully-skinned apps that draw
 * their own working window controls. */
static bool windowIsChromeless(const Window &window) {
    return window.titlebar_style == 3;
}

/* Windows whose top resize frame lives INSIDE the client, answered by
 * the window's own WM_NCHITTEST and the top resize strip: the hidden
 * styles, and chromeless windows. On Windows 10 a caption-less frame
 * with any non-client top draws it as a blank white bar, so chromeless
 * keeps real left/right/bottom borders (resize and shadow) and hands
 * the client the top edge, the frame Tauri gives its undecorated
 * windows. Two chromeless shapes keep the plain popup frame: transparent
 * windows, whose per-pixel present seeds hit-testable resize bands
 * around the client, and windows carrying a menu bar, which needs the
 * non-client top. */
static bool windowReclaimsTopFrame(const Window &window, bool has_menu) {
    if (windowUsesHiddenTitlebar(window)) return true;
    return windowIsChromeless(window) && !window.transparent && !has_menu;
}

static bool windowReclaimsTopFrame(const Window &window) {
    return windowReclaimsTopFrame(window, window.hwnd && GetMenu(window.hwnd) != nullptr);
}

static Window *hiddenTitlebarWindowForHwnd(Host *host, HWND hwnd) {
    if (!host || !hwnd) return nullptr;
    for (auto &entry : host->windows) {
        if (entry.second.hwnd == hwnd && windowUsesHiddenTitlebar(entry.second)) return &entry.second;
    }
    return nullptr;
}

static Window *chromelessWindowForHwnd(Host *host, HWND hwnd) {
    if (!host || !hwnd) return nullptr;
    for (auto &entry : host->windows) {
        if (entry.second.hwnd == hwnd && windowIsChromeless(entry.second)) return &entry.second;
    }
    return nullptr;
}

/* A monitor's effective DPI through shcore's GetDpiForMonitor (Windows
 * 8.1+), or 0 where shcore or the monitor is unavailable. */
static UINT effectiveMonitorDpi(HMONITOR monitor) {
    using GetDpiForMonitorFn = HRESULT(WINAPI *)(HMONITOR, int, UINT *, UINT *);
    static GetDpiForMonitorFn get_monitor_dpi = []() -> GetDpiForMonitorFn {
        HMODULE shcore = LoadLibraryW(L"shcore.dll");
        if (!shcore) return nullptr;
        return reinterpret_cast<GetDpiForMonitorFn>(
            reinterpret_cast<void *>(GetProcAddress(shcore, "GetDpiForMonitor")));
    }();
    if (!get_monitor_dpi || !monitor) return 0;
    UINT dpi_x = 0;
    UINT dpi_y = 0;
    /* 0 = MDT_EFFECTIVE_DPI, spelled numerically so headers that predate
     * shellscalingapi.h still compile. */
    if (get_monitor_dpi(monitor, 0, &dpi_x, &dpi_y) == S_OK && dpi_y > 0) return dpi_y;
    return 0;
}

/* Per-window DPI, resolved dynamically to mirror the awareness chain
 * the embedded manifest declares. GetDpiForWindow (Windows 10 1607+,
 * per-monitor v2 — modern Wine prefixes export it too) is preferred;
 * where it is absent, shcore's GetDpiForMonitor reports the effective
 * DPI of the window's monitor (Windows 8.1+, matching per-monitor v1
 * awareness); where shcore is absent too, the system DPI (matching
 * system-DPI awareness; older Wine prefixes land here through
 * systemDpi's GetDeviceCaps branch). A DPI-unaware process reports 96
 * on every branch, so logical points == client pixels there. */
static UINT dpiForWindow(HWND hwnd) {
    using GetDpiForWindowFn = UINT(WINAPI *)(HWND);
    static GetDpiForWindowFn get_dpi = reinterpret_cast<GetDpiForWindowFn>(
        reinterpret_cast<void *>(GetProcAddress(GetModuleHandleW(L"user32.dll"), "GetDpiForWindow")));
    if (get_dpi && hwnd) {
        const UINT dpi = get_dpi(hwnd);
        if (dpi > 0) return dpi;
    }
    if (hwnd) {
        const UINT dpi = effectiveMonitorDpi(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST));
        if (dpi > 0) return dpi;
    }
    return systemDpi();
}

/* The DPI a window on `monitor` has (a window that does not exist yet,
 * or a rect the window is not at right now), down the same chain as
 * dpiForWindow: the monitor's effective DPI, then the system DPI. */
static UINT dpiForMonitor(HMONITOR monitor) {
    const UINT dpi = effectiveMonitorDpi(monitor);
    return dpi > 0 ? dpi : systemDpi();
}

/* Caption metrics MUST scale with the monitor the window sits on, or a
 * mixed-dpi setup mis-sizes the reclaimed band; GetSystemMetricsForDpi
 * is resolved dynamically (Windows 10 1607+) with the process-global
 * metric as fallback. */
static int systemMetricForDpi(int index, UINT dpi) {
    using GetSystemMetricsForDpiFn = int(WINAPI *)(int, UINT);
    static GetSystemMetricsForDpiFn get_metric = reinterpret_cast<GetSystemMetricsForDpiFn>(
        reinterpret_cast<void *>(GetProcAddress(GetModuleHandleW(L"user32.dll"), "GetSystemMetricsForDpi")));
    if (get_metric) return get_metric(index, dpi);
    return GetSystemMetrics(index);
}

/* System DPI for sizing a window that does not exist yet and has no
 * requested origin (creation scales the requested logical content size
 * to physical pixels before the OS picks its monitor; the create path
 * re-sizes it if it lands on a monitor of another scale), and the tail
 * of dpiForWindow's chain
 * where no per-monitor API is available. GetDpiForSystem is resolved
 * dynamically (Windows 10 1607+) with the desktop DC's LOGPIXELSY,
 * then 96, as fallbacks. A DPI-unaware process reports 96 on every
 * branch, keeping points == pixels exactly as before. */
static UINT systemDpi() {
    using GetDpiForSystemFn = UINT(WINAPI *)();
    static GetDpiForSystemFn get_dpi = reinterpret_cast<GetDpiForSystemFn>(
        reinterpret_cast<void *>(GetProcAddress(GetModuleHandleW(L"user32.dll"), "GetDpiForSystem")));
    if (get_dpi) {
        const UINT dpi = get_dpi();
        if (dpi > 0) return dpi;
    }
    HDC dc = GetDC(nullptr);
    if (dc) {
        const int dpi = GetDeviceCaps(dc, LOGPIXELSY);
        ReleaseDC(nullptr, dc);
        if (dpi > 0) return (UINT)dpi;
    }
    return 96;
}

/* AdjustWindowRectEx pinned to an explicit DPI so the frame borders
 * match the monitor the window is being sized against; resolved
 * dynamically (Windows 10 1607+) with the classic system-metric call
 * as the fallback. */
static BOOL adjustWindowRectForDpi(RECT *rect, DWORD style, BOOL menu, DWORD ex_style, UINT dpi) {
    using AdjustWindowRectExForDpiFn = BOOL(WINAPI *)(LPRECT, DWORD, BOOL, DWORD, UINT);
    static AdjustWindowRectExForDpiFn adjust = reinterpret_cast<AdjustWindowRectExForDpiFn>(
        reinterpret_cast<void *>(GetProcAddress(GetModuleHandleW(L"user32.dll"), "AdjustWindowRectExForDpi")));
    if (adjust) return adjust(rect, style, menu, ex_style, dpi);
    return AdjustWindowRectEx(rect, style, menu, ex_style);
}

/* -------------------------------------------------------- window icons
 *
 * icon_path is the app's icon on every platform (the macOS host makes it
 * the Dock and app-switcher tile). Windows draws Alt+Tab, the taskbar
 * preview and the caption from the window's own icon, which only
 * WM_SETICON (or the class) provides, so each top-level window gets
 * icon_path at its DPI's large and small sizes. An empty or unreadable
 * icon_path falls back to the icon the build embedded in the executable,
 * and only an executable without one leaves windows on the system
 * default. */

extern "C" int native_sdk_windows_decode_image(const uint8_t *bytes, size_t bytes_len, uint8_t *pixels, size_t pixels_len, size_t max_pixels, size_t *out_width, size_t *out_height);

/* A 32-bit straight-alpha icon from RGBA pixels. CreateIconIndirect
 * copies both bitmaps; the mask is empty because the alpha channel
 * carries the shape. */
static HICON iconFromRgba(const uint8_t *rgba, int width, int height) {
    BITMAPV5HEADER header = {};
    header.bV5Size = sizeof(header);
    header.bV5Width = width;
    header.bV5Height = -height;
    header.bV5Planes = 1;
    header.bV5BitCount = 32;
    header.bV5Compression = BI_BITFIELDS;
    header.bV5RedMask = 0x00FF0000;
    header.bV5GreenMask = 0x0000FF00;
    header.bV5BlueMask = 0x000000FF;
    header.bV5AlphaMask = 0xFF000000;
    void *bits = nullptr;
    HBITMAP color = CreateDIBSection(nullptr, reinterpret_cast<BITMAPINFO *>(&header), DIB_RGB_COLORS, &bits, nullptr, 0);
    if (!color || !bits) {
        if (color) DeleteObject(color);
        return nullptr;
    }
    uint8_t *bgra = static_cast<uint8_t *>(bits);
    const size_t pixel_count = static_cast<size_t>(width) * static_cast<size_t>(height);
    for (size_t index = 0; index < pixel_count; ++index) {
        bgra[index * 4 + 0] = rgba[index * 4 + 2];
        bgra[index * 4 + 1] = rgba[index * 4 + 1];
        bgra[index * 4 + 2] = rgba[index * 4 + 0];
        bgra[index * 4 + 3] = rgba[index * 4 + 3];
    }
    const size_t mask_stride = ((static_cast<size_t>(width) + 15) / 16) * 2;
    std::vector<uint8_t> mask_bits(mask_stride * static_cast<size_t>(height), 0);
    HBITMAP mask = CreateBitmap(width, height, 1, 1, mask_bits.data());
    HICON icon = nullptr;
    if (mask) {
        ICONINFO info = {};
        info.fIcon = TRUE;
        info.hbmMask = mask;
        info.hbmColor = color;
        icon = CreateIconIndirect(&info);
        DeleteObject(mask);
    }
    DeleteObject(color);
    return icon;
}

/* A relative icon_path names a file of the packaged asset tree when the
 * app runs from a package, as WebView asset roots do (assetRootPath), and
 * stays relative to the working directory in development. */
static std::wstring iconFilePath(const std::string &icon_path) {
    std::wstring path = widen(icon_path);
    const bool absolute = !icon_path.empty() && (icon_path[0] == '\\' || icon_path[0] == '/' || (icon_path.size() > 1 && icon_path[1] == ':'));
    if (absolute) return path;
    const std::wstring &resources = packagedResourcesDirectory();
    if (resources.empty()) return path;
    std::wstring relative = path;
    std::replace(relative.begin(), relative.end(), L'/', L'\\');
    const std::wstring candidate = resources + L"\\" + relative;
    return regularFileExists(candidate) ? candidate : path;
}

/* The version of the file icon_path names, as loadIconFile resolves it:
 * zero when there is none, so the fallbacks stay put. */
static IconFileStamp iconFileStamp(const std::string &icon_path) {
    IconFileStamp stamp;
    if (icon_path.empty()) return stamp;
    WIN32_FILE_ATTRIBUTE_DATA data = {};
    if (!GetFileAttributesExW(iconFilePath(icon_path).c_str(), GetFileExInfoStandard, &data)) return stamp;
    stamp.write_time = (static_cast<uint64_t>(data.ftLastWriteTime.dwHighDateTime) << 32) | data.ftLastWriteTime.dwLowDateTime;
    stamp.bytes = (static_cast<uint64_t>(data.nFileSizeHigh) << 32) | data.nFileSizeLow;
    return stamp;
}

/* An icon file at exactly `size` pixels, owned by the caller (never
 * LR_SHARED: DestroyIcon leaves a shared icon alive). An .ico goes
 * through LoadImageW, which picks the file's best image for the size; any
 * other file (the PNG the SDK passes by default) is decoded through WIC
 * and scaled down to the size. */
static HICON loadIconFile(const std::string &icon_path, int size) {
    const std::wstring path = iconFilePath(icon_path);
    HICON icon = reinterpret_cast<HICON>(LoadImageW(nullptr, path.c_str(), IMAGE_ICON, size, size, LR_LOADFROMFILE));
    if (icon) return icon;
    std::string bytes;
    if (!readFileBytes(path, &bytes) || bytes.empty()) return nullptr;
    const size_t side = static_cast<size_t>(size);
    std::vector<uint8_t> rgba(side * side * 4);
    size_t width = 0;
    size_t height = 0;
    if (native_sdk_windows_decode_image(reinterpret_cast<const uint8_t *>(bytes.data()), bytes.size(), rgba.data(), rgba.size(), side * side, &width, &height) != 1) return nullptr;
    return iconFromRgba(rgba.data(), static_cast<int>(width), static_cast<int>(height));
}

/* The icon the build compiled into the executable (ICON 1, written by
 * src/tooling/windows_resources.zig) at exactly `size` pixels, owned by
 * the caller, or null for an executable built without one. */
static HICON loadEmbeddedIcon(int size) {
    return reinterpret_cast<HICON>(LoadImageW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(1), IMAGE_ICON, size, size, 0));
}

/* The app's icon at `size`: icon_path, else the executable's own icon,
 * which every app build embeds. A packaged frontend app ships no
 * assets\icon.png, and an empty or unreadable icon_path is no reason to
 * show the system default while the exe carries the app's icon. */
static HICON loadAppIcon(const std::string &icon_path, int size) {
    if (size <= 0) return nullptr;
    if (!icon_path.empty()) {
        if (HICON icon = loadIconFile(icon_path, size)) return icon;
    }
    return loadEmbeddedIcon(size);
}

static HICON loadWindowIcon(Host *host, int size) {
    return loadAppIcon(host->icon_path, size);
}

/* At creation, before the first show, and again on WM_DPICHANGED.
 * WM_SETICON takes no ownership: the host's pair for this DPI outlives
 * every window it is set on. */
static void applyWindowIcon(Host *host, HWND hwnd) {
    if (!host || !hwnd) return;
    const UINT dpi = dpiForWindow(hwnd);
    WindowIconPair &icons = host->window_icons[dpi];
    if (!icons.large_icon) icons.large_icon = loadWindowIcon(host, systemMetricForDpi(SM_CXICON, dpi));
    if (!icons.small_icon) icons.small_icon = loadWindowIcon(host, systemMetricForDpi(SM_CXSMICON, dpi));
    if (icons.large_icon) SendMessageW(hwnd, WM_SETICON, ICON_BIG, reinterpret_cast<LPARAM>(icons.large_icon));
    if (icons.small_icon) SendMessageW(hwnd, WM_SETICON, ICON_SMALL, reinterpret_cast<LPARAM>(icons.small_icon));
}

/* Only once no window can still draw them. */
static void destroyWindowIcons(Host *host) {
    for (auto &entry : host->window_icons) {
        if (entry.second.large_icon) DestroyIcon(entry.second.large_icon);
        if (entry.second.small_icon) DestroyIcon(entry.second.small_icon);
    }
    host->window_icons.clear();
}

/* Thickness of the top resize frame (sizing border + padded border) at
 * the window's dpi: the WM_NCCALCSIZE maximize inset and the
 * WM_NCHITTEST top resize band are both exactly this tall. */
static int hiddenFrameTopThickness(HWND hwnd) {
    const UINT dpi = dpiForWindow(hwnd);
    return systemMetricForDpi(SM_CYSIZEFRAME, dpi) + systemMetricForDpi(SM_CXPADDEDBORDER, dpi);
}

/* The top resize band's hit code for a client point: `thickness` rows
 * tall, with corner slivers as wide as the side borders so the diagonal
 * grips survive at the very top; HTNOWHERE outside the band. */
static constexpr LRESULT topResizeBandHitCode(int x, int y, int client_width, int thickness, int corner) {
    if (y < 0 || y >= thickness || x < 0 || x >= client_width) return HTNOWHERE;
    if (x < corner) return HTTOPLEFT;
    if (x >= client_width - corner) return HTTOPRIGHT;
    return HTTOP;
}

static_assert(
    topResizeBandHitCode(3, 2, 1040, 8, 8) == HTTOPLEFT &&
    topResizeBandHitCode(8, 2, 1040, 8, 8) == HTTOP &&
    topResizeBandHitCode(1031, 7, 1040, 8, 8) == HTTOP &&
    topResizeBandHitCode(1032, 7, 1040, 8, 8) == HTTOPRIGHT &&
    topResizeBandHitCode(520, 8, 1040, 8, 8) == HTNOWHERE &&
    topResizeBandHitCode(520, -1, 1040, 8, 8) == HTNOWHERE,
    "the top band is exactly `thickness` rows tall with `corner`-wide diagonal grips");

/* The top resize band of a window that reclaims its top frame, in the
 * window's client coordinates. Only a restored resizable window has one:
 * a maximized window does not resize and a fixed one never does. Every
 * surface that answers for the band — the window itself, canvas children
 * handing it back, and the top resize strip — asks here. */
static LRESULT topResizeBandHit(const Window &window, POINT client) {
    if (!window.hwnd || !windowReclaimsTopFrame(window)) return HTNOWHERE;
    if (!window.resizable || IsZoomed(window.hwnd) || IsIconic(window.hwnd)) return HTNOWHERE;
    RECT rect = {};
    GetClientRect(window.hwnd, &rect);
    const UINT dpi = dpiForWindow(window.hwnd);
    const int corner = systemMetricForDpi(SM_CXSIZEFRAME, dpi) + systemMetricForDpi(SM_CXPADDEDBORDER, dpi);
    return topResizeBandHitCode(client.x, client.y, rect.right - rect.left, hiddenFrameTopThickness(window.hwnd), corner);
}

/* ------------------------------------------------------------------------
 * Top resize strip.
 *
 * A child covering the top band must hand it back to the window. Canvas
 * surfaces in hidden-titlebar windows do (they answer HTTRANSPARENT
 * there), but a WebView2 child belongs to the browser process and never
 * consults its parent, so under WebView content the band was only
 * resizable where WebView2's own drag-region windows happened to answer
 * it. The strip is a same-thread, unpainted child kept above every
 * content child across the band: it answers the window's band hit codes
 * itself (the cursor follows from them) and forwards the press to the
 * window, whose DefWindowProc runs the system size loop. Tauri recovers
 * the top edge of its undecorated windows the same way. WS_EX_TRANSPARENT
 * keeps the strip out of its siblings' visible regions: the WebView
 * containers clip siblings, and without it the band shows the window
 * background instead of the content under it. */

static Window *windowForTopResizeStrip(Host *host, HWND strip) {
    if (!host || !strip) return nullptr;
    for (auto &entry : host->windows) {
        if (entry.second.top_resize_strip == strip) return &entry.second;
    }
    return nullptr;
}

static LRESULT CALLBACK topResizeStripProc(HWND strip, UINT message, WPARAM wparam, LPARAM lparam) {
    Host *host = reinterpret_cast<Host *>(GetWindowLongPtrW(strip, GWLP_USERDATA));
    switch (message) {
        case WM_NCHITTEST: {
            Window *window = windowForTopResizeStrip(host, strip);
            if (!window || !window->hwnd) return HTTRANSPARENT;
            POINT point = { (int)(short)LOWORD(lparam), (int)(short)HIWORD(lparam) };
            ScreenToClient(window->hwnd, &point);
            const LRESULT hit = topResizeBandHit(*window, point);
            return hit != HTNOWHERE ? hit : HTTRANSPARENT;
        }
        case WM_NCLBUTTONDOWN:
        case WM_NCLBUTTONDBLCLK:
            /* Same thread, so the window's own non-client handling runs
             * synchronously with the original screen point: the size loop
             * for a press, the vertical maximize for a double-click. */
            if (wparam == HTTOP || wparam == HTTOPLEFT || wparam == HTTOPRIGHT) {
                Window *window = windowForTopResizeStrip(host, strip);
                if (window && window->hwnd) return SendMessageW(window->hwnd, message, wparam, lparam);
            }
            break;
        case WM_ERASEBKGND:
            return 1;
        case WM_PAINT: {
            PAINTSTRUCT paint = {};
            BeginPaint(strip, &paint);
            EndPaint(strip, &paint);
            return 0;
        }
        default:
            break;
    }
    return DefWindowProcW(strip, message, wparam, lparam);
}

static const wchar_t *topResizeStripClassName(Host *host) {
    static bool registered = false;
    if (!registered) {
        WNDCLASSEXW wc = {};
        wc.cbSize = sizeof(wc);
        wc.lpfnWndProc = topResizeStripProc;
        wc.hInstance = host->instance;
        wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
        wc.lpszClassName = L"NativeSdkTopResizeStrip";
        registered = RegisterClassExW(&wc) != 0;
    }
    return L"NativeSdkTopResizeStrip";
}

/* Whether any WebView container reaches into the window's top band. */
static bool webViewCoversTopBand(Host *host, const Window &window, int band) {
    RECT client = {};
    GetClientRect(window.hwnd, &client);
    const RECT band_rect = { 0, 0, client.right - client.left, band };
    for (auto &entry : host->webviews) {
        const ChildWebView &webview = entry.second;
        if (webview.window_id != window.id || !webview.hwnd) continue;
        if (!(GetWindowLongPtrW(webview.hwnd, GWL_STYLE) & WS_VISIBLE)) continue;
        RECT bounds = {};
        GetWindowRect(webview.hwnd, &bounds);
        POINT top_left = { bounds.left, bounds.top };
        POINT bottom_right = { bounds.right, bounds.bottom };
        ScreenToClient(window.hwnd, &top_left);
        ScreenToClient(window.hwnd, &bottom_right);
        const RECT local = { top_left.x, top_left.y, bottom_right.x, bottom_right.y };
        RECT overlap = {};
        if (IntersectRect(&overlap, &local, &band_rect)) return true;
    }
    return false;
}

/* Show, size and raise the strip over the band of a restored resizable
 * window that reclaims its top frame; hide it otherwise. Chromeless
 * windows always take it: their content children answer the band as
 * client. Hidden-titlebar windows take it only while a WebView covers the
 * band, so canvas windows keep their own band and the DWM keeps first
 * claim on its caption buttons. Runs after every geometry, state, or
 * child z-order change. */
static void syncTopResizeStrip(Host *host, uint64_t window_id) {
    if (!host) return;
    auto found = host->windows.find(window_id);
    if (found == host->windows.end() || !found->second.hwnd) return;
    Window &window = found->second;
    const int band = hiddenFrameTopThickness(window.hwnd);
    const bool wanted = windowReclaimsTopFrame(window) && window.resizable && !window.click_through &&
        !IsZoomed(window.hwnd) && !IsIconic(window.hwnd) &&
        (windowIsChromeless(window) || webViewCoversTopBand(host, window, band));
    if (!wanted) {
        if (window.top_resize_strip) ShowWindow(window.top_resize_strip, SW_HIDE);
        return;
    }
    if (!window.top_resize_strip) {
        HWND strip = CreateWindowExW(WS_EX_TRANSPARENT, topResizeStripClassName(host), L"", WS_CHILD | WS_CLIPSIBLINGS,
            0, 0, 0, 0, window.hwnd, nullptr, host->instance, nullptr);
        if (!strip) return;
        SetWindowLongPtrW(strip, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(host));
        window.top_resize_strip = strip;
    }
    RECT client = {};
    GetClientRect(window.hwnd, &client);
    SetWindowPos(window.top_resize_strip, HWND_TOP, 0, 0, client.right - client.left, band, SWP_NOACTIVATE | SWP_SHOWWINDOW);
}

/* Height of the standard caption band (frame + caption) at the window's
 * dpi — the DWM frame extension depth, and the chrome-channel top inset
 * fallback when the live button rects are unavailable. */
static int hiddenCaptionBandHeight(HWND hwnd) {
    const UINT dpi = dpiForWindow(hwnd);
    return systemMetricForDpi(SM_CYCAPTION, dpi) + hiddenFrameTopThickness(hwnd);
}

/* The DWM caption-button cluster (min/max/close union) in CLIENT
 * coordinates. WM_GETTITLEBARINFOEX is answered by DefWindowProc from
 * the same style + metrics the DWM lays the buttons out from, so the
 * rects track dpi, maximize (where the whole cluster shifts inward),
 * and RTL layouts without this host re-deriving any of it. rgrect
 * indices: 2 minimize, 3 maximize, 5 close (0 is the bar, 4 help). */
static bool captionButtonsClientRect(HWND hwnd, RECT *out) {
    if (!hwnd) return false;
    TITLEBARINFOEX info = {};
    info.cbSize = sizeof(info);
    SendMessageW(hwnd, WM_GETTITLEBARINFOEX, 0, reinterpret_cast<LPARAM>(&info));
    const int indices[3] = { 2, 3, 5 };
    RECT cluster = {};
    bool any = false;
    for (int index : indices) {
        const RECT &rect = info.rgrect[index];
        if (rect.right <= rect.left || rect.bottom <= rect.top) continue;
        if (!any) {
            cluster = rect;
        } else {
            cluster.left = cluster.left < rect.left ? cluster.left : rect.left;
            cluster.top = cluster.top < rect.top ? cluster.top : rect.top;
            cluster.right = cluster.right > rect.right ? cluster.right : rect.right;
            cluster.bottom = cluster.bottom > rect.bottom ? cluster.bottom : rect.bottom;
        }
        any = true;
    }
    if (!any) return false;
    POINT top_left = { cluster.left, cluster.top };
    POINT bottom_right = { cluster.right, cluster.bottom };
    ScreenToClient(hwnd, &top_left);
    ScreenToClient(hwnd, &bottom_right);
    out->left = top_left.x;
    out->top = top_left.y;
    out->right = bottom_right.x;
    out->bottom = bottom_right.y;
    return out->right > out->left && out->bottom > out->top;
}

/* Extend the DWM frame over the reclaimed caption band so the system
 * caption buttons composite there. Idempotent; re-applied on WM_ACTIVATE
 * because a composition restart (session reconnect) drops extensions. */
static void applyHiddenTitlebarFrame(Window &window) {
    if (!window.hwnd || !windowUsesHiddenTitlebar(window)) return;
    const DwmApi &dwm = dwmApi();
    if (!dwm.extend_frame) return;
    MARGINS margins = { 0, 0, hiddenCaptionBandHeight(window.hwnd), 0 };
    dwm.extend_frame(window.hwnd, &margins);
}

/* The NORMAL-state (restored) frame around a window's content, as
 * physical-pixel insets on each edge, for the window's style at `dpi`:
 * exactly what WM_NCCALCSIZE takes from the outer rect. Standard windows
 * get AdjustWindowRectEx's whole frame. Styles that reclaim their top
 * frame keep only the left, right, and bottom borders of their REAL
 * style (DefWindowProc lays those out, the custom calc then hands the
 * top back to the client), plus the menu bar strip when one is attached.
 * The borders must come from the real style: dropping WS_CAPTION to get
 * "borders without a caption" also drops WS_BORDER, one pixel per edge,
 * and the hidden styles then opened 2x1 px smaller than requested — a
 * window that shrank on every relaunch. Create (content -> outer), the
 * min-size floor, and the placement cache (outer -> content) all convert
 * through here, so the conversions are exact inverses. */
static RECT normalFrameInsets(const Window &window, DWORD style, DWORD ex_style, bool has_menu, UINT dpi) {
    RECT frame = { 0, 0, 0, 0 };
    const bool reclaims_top = windowReclaimsTopFrame(window, has_menu);
    adjustWindowRectForDpi(&frame, style, (has_menu && !reclaims_top) ? TRUE : FALSE, ex_style, dpi);
    RECT insets = { -frame.left, -frame.top, frame.right, frame.bottom };
    if (reclaims_top) insets.top = has_menu ? systemMetricForDpi(SM_CYMENU, dpi) : 0;
    return insets;
}

/* Outer (track) size for a CONTENT size already scaled to physical
 * pixels (see physicalContentExtent for the rounding). */
static SIZE outerSizeForContent(const Window &window, DWORD style, DWORD ex_style, bool has_menu, double content_width, double content_height, UINT dpi) {
    const RECT insets = normalFrameInsets(window, style, ex_style, has_menu, dpi);
    SIZE outer = {};
    outer.cx = physicalContentExtent(content_width) + insets.left + insets.right;
    outer.cy = physicalContentExtent(content_height) + insets.top + insets.bottom;
    return outer;
}

/* The gpu-surface child's origin in its parent's client coordinates. */
static POINT childOriginInParentClient(HWND child, HWND parent) {
    RECT rect = {};
    GetWindowRect(child, &rect);
    POINT origin = { rect.left, rect.top };
    ScreenToClient(parent, &origin);
    return origin;
}

/* A view-local logical point against the view's drag mirror: inside any
 * exclusion -> not draggable (the widget keeps its press), else inside
 * any region -> draggable. */
static bool pointInHiddenDragRegion(const NativeView &view, double x, double y) {
    for (const DragRegionRect &rect : view.drag_regions) {
        if (!rect.exclusion) continue;
        if (x >= rect.x && x < rect.x + rect.width && y >= rect.y && y < rect.y + rect.height) return false;
    }
    for (const DragRegionRect &rect : view.drag_regions) {
        if (rect.exclusion) continue;
        if (x >= rect.x && x < rect.x + rect.width && y >= rect.y && y < rect.y + rect.height) return true;
    }
    return false;
}

/* A parent-client point against every canvas child's drag mirror. */
static bool windowDragRegionHit(Host *host, const Window &window, POINT client) {
    if (!host || !window.hwnd) return false;
    for (auto &entry : host->native_views) {
        const NativeView &view = entry.second;
        if (view.window_id != window.id || view.kind != kViewGpuSurface || !view.hwnd) continue;
        if (view.drag_regions.empty()) continue;
        const POINT origin = childOriginInParentClient(view.hwnd, window.hwnd);
        const double scale = gpuSurfaceScale(view.hwnd);
        if (scale <= 0) continue;
        const double local_x = (double)(client.x - origin.x) / scale;
        const double local_y = (double)(client.y - origin.y) / scale;
        if (pointInHiddenDragRegion(view, local_x, local_y)) return true;
    }
    return false;
}

/* Cut the caption-button cluster out of the presented canvas: fill it
 * with GDI black, whose ZERO alpha byte tells the DWM (whose frame
 * extends over the band) to composite its own caption material and the
 * real min/max/close buttons there instead of the app's pixels. This is
 * the one spot the app's surface yields to the OS; everywhere else in
 * the band the present path's alpha-255 pixels win, so the header
 * visually extends into the titlebar like the macOS hidden-inset shape. */
static void punchHiddenCaptionButtonHole(Host *host, const NativeView &view, HWND hwnd, HDC dc) {
    if (!host) return;
    auto found = host->windows.find(view.window_id);
    if (found == host->windows.end() || !found->second.hwnd || !windowUsesHiddenTitlebar(found->second)) return;
    RECT cluster = {};
    if (!captionButtonsClientRect(found->second.hwnd, &cluster)) return;
    const POINT origin = childOriginInParentClient(hwnd, found->second.hwnd);
    RECT local = { cluster.left - origin.x, cluster.top - origin.y, cluster.right - origin.x, cluster.bottom - origin.y };
    FillRect(dc, &local, reinterpret_cast<HBRUSH>(GetStockObject(BLACK_BRUSH)));
}

/* Keep the DWM caption material behind the punched button hole matched
 * to the app's own header: sample the presented pixel just leading of
 * the cluster at its vertical middle and push it as the Windows 11
 * caption color (plus the immersive dark flag, which picks the button
 * glyph/hover palette). Older builds reject the attribute and keep the
 * system caption material — the buttons still draw and work. */
static void syncHiddenCaptionColor(Window &window, const NativeView &view, const uint8_t *rgba8, size_t width, size_t height) {
    if (!windowUsesHiddenTitlebar(window) || !window.hwnd || !view.hwnd) return;
    const DwmApi &dwm = dwmApi();
    if (!dwm.set_window_attribute) return;
    RECT cluster = {};
    if (!captionButtonsClientRect(window.hwnd, &cluster)) return;
    const POINT origin = childOriginInParentClient(view.hwnd, window.hwnd);
    const LONG sample_x = cluster.left - origin.x - 8;
    const LONG sample_y = (cluster.top + cluster.bottom) / 2 - origin.y;
    if (sample_x < 0 || sample_y < 0 ||
        static_cast<size_t>(sample_x) >= width || static_cast<size_t>(sample_y) >= height) return;
    const uint8_t *pixel = rgba8 + (static_cast<size_t>(sample_y) * width + static_cast<size_t>(sample_x)) * 4;
    const COLORREF color = RGB(pixel[0], pixel[1], pixel[2]);
    if (window.hidden_caption_color_set && window.hidden_caption_color == color) return;
    window.hidden_caption_color = color;
    window.hidden_caption_color_set = true;
    dwm.set_window_attribute(window.hwnd, kDwmwaCaptionColor, &color, sizeof(color));
    const BOOL dark = (299 * pixel[0] + 587 * pixel[1] + 114 * pixel[2]) / 1000 < 128 ? TRUE : FALSE;
    dwm.set_window_attribute(window.hwnd, kDwmwaUseImmersiveDarkMode, &dark, sizeof(dark));
}

/* Hidden-titlebar caption buttons must use the color that actually reached
 * the backing target: gradients, images, blur, and path geometry can all
 * differ from a retained command's bounding-box approximation. This is the
 * packet path's only GPU readback; it runs only when this surface covers the
 * caption sample and the packet dirtied that pixel (or established a fresh
 * backing). A failed sample falls back to the diagnostic heuristic. */
static void syncHiddenCaptionColorFromPacket(
    Host *host, Window &window, NativeView &view, const WindowsGpuPresentInfo &info,
    double surface_width, double surface_height) {
    if (!host || !view.gpu_surface || !windowUsesHiddenTitlebar(window) || !window.hwnd || !view.hwnd) return;
    const DwmApi &dwm = dwmApi();
    if (!dwm.set_window_attribute) return;
    RECT cluster = {};
    if (!captionButtonsClientRect(window.hwnd, &cluster)) return;
    const POINT origin = childOriginInParentClient(view.hwnd, window.hwnd);
    const POINT sample = {
        cluster.left - origin.x - 8,
        (cluster.top + cluster.bottom) / 2 - origin.y,
    };
    RECT client = {};
    if (!GetClientRect(view.hwnd, &client) || !PtInRect(&client, sample)) return;
    const bool same_sample = view.gpu_caption_sample_valid &&
        view.gpu_caption_sample_x == sample.x && view.gpu_caption_sample_y == sample.y;
    if (same_sample && info.dirty_rect_count > 0) {
        bool sample_changed = false;
        for (size_t index = 0; index < info.dirty_rect_count; ++index) {
            if (PtInRect(&info.dirty_rects[index], sample)) {
                sample_changed = true;
                break;
            }
        }
        if (!sample_changed) return;
    }
    const double scale = gpuSurfaceScale(view.hwnd);
    if (!(scale > 0)) return;
    const double sample_x = static_cast<double>(sample.x) / scale;
    const double sample_y = static_cast<double>(sample.y) / scale;
    if (sample_x >= surface_width || sample_y >= surface_height) return;
    uint32_t packed = 0;
    if (!view.gpu_surface->readColorAt(sample_x, sample_y, &packed)) {
        packed = view.gpu_surface->representativeColorAt(sample_x, sample_y);
    }
    view.gpu_caption_sample_valid = true;
    view.gpu_caption_sample_x = sample.x;
    view.gpu_caption_sample_y = sample.y;
    const uint8_t red = (uint8_t)((packed >> 16) & 0xff);
    const uint8_t green = (uint8_t)((packed >> 8) & 0xff);
    const uint8_t blue = (uint8_t)(packed & 0xff);
    const COLORREF color = RGB(red, green, blue);
    if (window.hidden_caption_color_set && window.hidden_caption_color == color) return;
    window.hidden_caption_color = color;
    window.hidden_caption_color_set = true;
    dwm.set_window_attribute(window.hwnd, kDwmwaCaptionColor, &color, sizeof(color));
    const BOOL dark = (299 * red + 587 * green + 114 * blue) / 1000 < 128 ? TRUE : FALSE;
    dwm.set_window_attribute(window.hwnd, kDwmwaUseImmersiveDarkMode, &dark, sizeof(dark));
}

static uint32_t gpuModifierFlags() {
    uint32_t flags = 0;
    if (keyDown(VK_CONTROL)) flags |= kShortcutModifierPrimary | kShortcutModifierControl;
    if (keyDown(VK_MENU)) flags |= kShortcutModifierOption;
    if (keyDown(VK_SHIFT)) flags |= kShortcutModifierShift;
    if (keyDown(VK_LWIN) || keyDown(VK_RWIN)) flags |= kShortcutModifierCommand;
    return flags;
}

static void emitGpuSurfaceEvent(Host *host, const NativeView &view, WindowsEvent &event) {
    if (!host || !host->callback) return;
    event.window_id = view.window_id;
    event.view_label = view.label.c_str();
    event.view_label_len = view.label.size();
    if (!event.key_text) event.key_text = "";
    if (!event.input_text) event.input_text = "";
    host->callback(host->callback_context, &event);
}

static void emitGpuSurfaceInput(Host *host, NativeView &view, int input_kind, double x, double y, int button, double delta_x, double delta_y, const char *key, const char *text, uint32_t modifiers) {
    WindowsEvent event = {};
    event.kind = kGpuSurfaceInput;
    event.x = x;
    event.y = y;
    event.timestamp_ns = gpuTimestampNs();
    event.input_kind = input_kind;
    event.button = button;
    event.delta_x = delta_x;
    event.delta_y = delta_y;
    event.key_text = key ? key : "";
    event.key_text_len = key ? strlen(key) : 0;
    event.input_text = text ? text : "";
    event.input_text_len = text ? strlen(text) : 0;
    event.shortcut_modifiers = modifiers;
    emitGpuSurfaceEvent(host, view, event);
}

/* Text/composition emit variant: no pointer payload, optional byte cursor
 * into the UTF-8 text (mirrors native_sdk_emit_gpu_surface_text_input in
 * the GTK host and emitTextInputEventWithKind in the AppKit host). */
static void emitGpuSurfaceTextInput(Host *host, NativeView &view, int input_kind, const std::string &text, bool has_composition_cursor, size_t composition_cursor) {
    WindowsEvent event = {};
    event.kind = kGpuSurfaceInput;
    event.timestamp_ns = gpuTimestampNs();
    event.input_kind = input_kind;
    event.key_text = "";
    event.key_text_len = 0;
    event.input_text = text.c_str();
    event.input_text_len = text.size();
    event.has_composition_cursor = has_composition_cursor ? 1 : 0;
    event.composition_cursor = has_composition_cursor ? composition_cursor : 0;
    emitGpuSurfaceEvent(host, view, event);
}

/* Fetch one composition string (GCS_COMPSTR / GCS_RESULTSTR) from the
 * input context. ImmGetCompositionStringW returns a byte count for the
 * sizing call and the data for the filling call; errors return empty. */
static std::wstring gpuImeCompositionString(HIMC imc, DWORD kind) {
    const LONG bytes = ImmGetCompositionStringW(imc, kind, nullptr, 0);
    if (bytes <= 0) return std::wstring();
    std::wstring value((size_t)bytes / sizeof(WCHAR), L'\0');
    if (value.empty()) return value;
    const LONG copied = ImmGetCompositionStringW(imc, kind, value.data(), (DWORD)bytes);
    if (copied <= 0) return std::wstring();
    value.resize((size_t)copied / sizeof(WCHAR));
    return value;
}

/* Clamp a GCS_CURSORPOS value (UTF-16 code units into the preedit) to a
 * character boundary and convert it into a UTF-8 byte offset, the cursor
 * unit the shared gpu_surface contract uses (the GTK host converts Pango's
 * char offsets the same way). A cursor landing on a low surrogate is
 * nudged past the pair so the substring below never splits a code point. */
static size_t gpuImeCursorBytes(const std::wstring &preedit, LONG cursor_units) {
    size_t units = cursor_units < 0 ? preedit.size() : (size_t)cursor_units;
    if (units > preedit.size()) units = preedit.size();
    if (units < preedit.size() && preedit[units] >= 0xDC00 && preedit[units] <= 0xDFFF) units += 1;
    return narrow(preedit.substr(0, units)).size();
}

/* How a GCS_RESULTSTR commit maps onto the shared composition events.
 * Mirrors AppKit insertText / GTK im-commit: committing exactly the
 * pending preedit is a commit of the composition the runtime already
 * buffers; committing different text (or with no composition at all)
 * inserts the result, cancelling any pending preedit first. */
enum GpuImeCommitAction {
    kGpuImeCommitComposition = 0,
    kGpuImeCancelThenInsert = 1,
    kGpuImeInsertOnly = 2,
};

static GpuImeCommitAction gpuImeCommitAction(const std::string &pending_preedit, const std::string &result) {
    if (pending_preedit.empty()) return kGpuImeInsertOnly;
    return pending_preedit == result ? kGpuImeCommitComposition : kGpuImeCancelThenInsert;
}

/* WM_IME_COMPOSITION. Handles GCS_RESULTSTR before GCS_COMPSTR: IMEs that
 * commit one segment and keep composing the next (e.g. Japanese phrase
 * conversion) pack both into a single message, and the commit belongs to
 * the old composition. */
static void gpuSurfaceImeComposition(Host *host, NativeView &view, HWND hwnd, LPARAM lparam) {
    HIMC imc = ImmGetContext(hwnd);
    if (!imc) return;

    if (lparam & GCS_RESULTSTR) {
        const std::string result = narrow(gpuImeCompositionString(imc, GCS_RESULTSTR));
        const std::string pending = view.gpu_ime_preedit;
        view.gpu_ime_preedit.clear();
        if (!result.empty()) {
            switch (gpuImeCommitAction(pending, result)) {
                case kGpuImeCommitComposition:
                    emitGpuSurfaceTextInput(host, view, kGpuInputImeCommitComposition, std::string(), false, 0);
                    break;
                case kGpuImeCancelThenInsert:
                    emitGpuSurfaceTextInput(host, view, kGpuInputImeCancelComposition, std::string(), false, 0);
                    emitGpuSurfaceTextInput(host, view, kGpuInputTextInput, result, false, 0);
                    break;
                case kGpuImeInsertOnly:
                    emitGpuSurfaceTextInput(host, view, kGpuInputTextInput, result, false, 0);
                    break;
            }
        } else if (!pending.empty()) {
            emitGpuSurfaceTextInput(host, view, kGpuInputImeCancelComposition, std::string(), false, 0);
        }
    }

    /* A cursor-only update (caret moved inside an unchanged preedit)
     * still re-reads GCS_COMPSTR — the string is current in the context —
     * and re-emits set_composition so the runtime tracks the caret. */
    const bool composition_update = (lparam & GCS_COMPSTR) != 0 || ((lparam & GCS_CURSORPOS) != 0 && !view.gpu_ime_preedit.empty());
    if (composition_update) {
        const std::wstring preedit_wide = gpuImeCompositionString(imc, GCS_COMPSTR);
        if (preedit_wide.empty()) {
            if (!view.gpu_ime_preedit.empty()) {
                view.gpu_ime_preedit.clear();
                emitGpuSurfaceTextInput(host, view, kGpuInputImeCancelComposition, std::string(), false, 0);
            }
        } else {
            LONG cursor_units = -1;
            if (lparam & GCS_CURSORPOS) cursor_units = ImmGetCompositionStringW(imc, GCS_CURSORPOS, nullptr, 0);
            const size_t cursor_bytes = gpuImeCursorBytes(preedit_wide, cursor_units);
            view.gpu_ime_preedit = narrow(preedit_wide);
            emitGpuSurfaceTextInput(host, view, kGpuInputImeSetComposition, view.gpu_ime_preedit, true, cursor_bytes);
        }
    }

    ImmReleaseContext(hwnd, imc);
}

/* Emit a gpu_surface_resize when the child's logical size or device scale
 * differ from the last emitted values. Returns true when an event was sent. */
static bool syncGpuSurfaceGeometry(Host *host, NativeView &view, double width, double height, double scale) {
    if (width == view.gpu_emitted_width && height == view.gpu_emitted_height && scale == view.gpu_emitted_scale) return false;
    view.gpu_emitted_width = width;
    view.gpu_emitted_height = height;
    view.gpu_emitted_scale = scale;
    WindowsEvent event = {};
    event.kind = kGpuSurfaceResize;
    event.x = view.x;
    event.y = view.y;
    event.width = width;
    event.height = height;
    event.scale = scale;
    event.timestamp_ns = gpuTimestampNs();
    emitGpuSurfaceEvent(host, view, event);
    return true;
}

static bool gpuSurfaceLogicalSize(const NativeView &view, HWND hwnd, double scale, double *out_width, double *out_height) {
    RECT rect = {};
    GetClientRect(hwnd, &rect);
    double width = scale > 0 ? (double)(rect.right - rect.left) / scale : 0;
    double height = scale > 0 ? (double)(rect.bottom - rect.top) / scale : 0;
    if (width <= 0 && view.width > 0) width = view.width;
    if (height <= 0 && view.height > 0) height = view.height;
    *out_width = width;
    *out_height = height;
    return width > 0 && height > 0;
}

/* Advance the pacing clock for an emission that was SCHEDULED at
 * lastEmit + interval (the macOS host's clock discipline, mirrored):
 * stamping fire time would fold WM_TIMER's delivery latency into every
 * period, so the paced loop would drift slow; stamping the scheduled
 * deadline keeps the average period exactly one frame interval (jitter
 * stays, drift doesn't). A fire more than one interval late advances to
 * the last GRID point at or before now — whole missed intervals are
 * skipped, never queued as a catch-up burst, and a re-base from fire
 * time (which would stretch every following period by the delivery
 * latency) never happens. */
static void gpuSurfaceAdvancePacingClock(NativeView &view) {
    const uint64_t now = gpuTimestampNs();
    if (view.gpu_last_emit_ns == 0) {
        view.gpu_last_emit_ns = now;
        return;
    }
    const uint64_t scheduled_ns = view.gpu_last_emit_ns + kGpuFrameIntervalNs;
    if (now < scheduled_ns) {
        /* Fired before the deadline (timer granularity); re-basing at
         * now keeps the next delay a full interval. */
        view.gpu_last_emit_ns = now;
    } else {
        view.gpu_last_emit_ns = scheduled_ns + ((now - scheduled_ns) / kGpuFrameIntervalNs) * kGpuFrameIntervalNs;
    }
}

/* Frame completions run on the occluded heartbeat when the surface has
 * presented at least once and its window is off the glass — iconic, or
 * alive-but-hidden under close_policy .hide (see kGpuOccludedHeartbeatNs:
 * both facts are reliable, and a policy-hidden menu-bar app would
 * otherwise spin its frame loop full-rate for days). First-present
 * exemption as on macOS, so surface establishment (and the nonblank
 * verdict automation reads) is never throttled. */
static bool gpuSurfaceOccludedPacingActive(Host *host, const NativeView &view) {
    if (!view.gpu_presented || !view.hwnd) return false;
    if (host) {
        auto owner = host->windows.find(view.window_id);
        if (owner != host->windows.end() && owner->second.policy_hidden) return true;
    }
    HWND root = GetAncestor(view.hwnd, GA_ROOT);
    return root != nullptr && IsIconic(root);
}

/* SetTimer can round a nominal 16.67 ms frame delay onto the legacy system
 * timer grid. A high-resolution waitable timer expresses the EARLIEST pending
 * surface deadline directly and participates
 * in the UI thread's MsgWaitForMultipleObjectsEx loop. The per-HWND WM_TIMER
 * remains armed as a fallback for older Windows/builds that reject the high-
 * resolution flag; it is not the normal cadence source.
 *
 * This is one process-owned handle, not one timer per surface. Refreshing
 * scans the small native-view table and re-arms to the earliest single-flight
 * deadline. Callback-driven view destruction is safe because no NativeView
 * pointer crosses the wait. */
static void gpuSurfaceRefreshFrameWakeTimer(Host *host) {
    if (!host) return;
    const uint64_t now = gpuTimestampNs();
    uint64_t earliest_ns = UINT64_MAX;
    for (const auto &entry : host->native_views) {
        const NativeView &view = entry.second;
        if (view.kind != kViewGpuSurface || !view.hwnd || !view.gpu_emission_scheduled) continue;
        const uint64_t pace_ns = (!view.gpu_prompt_frame_pending && gpuSurfaceOccludedPacingActive(host, view)) ? kGpuOccludedHeartbeatNs : kGpuFrameIntervalNs;
        const uint64_t due_ns = view.gpu_last_emit_ns == 0 ? now : view.gpu_last_emit_ns + pace_ns;
        earliest_ns = std::min(earliest_ns, due_ns);
    }

    if (earliest_ns == UINT64_MAX) {
        if (host->gpu_frame_wake_timer) CancelWaitableTimer(host->gpu_frame_wake_timer);
        return;
    }
    if (!host->gpu_frame_wake_timer) {
        host->gpu_frame_wake_timer = CreateWaitableTimerExW(
            nullptr, nullptr, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION,
            TIMER_MODIFY_STATE | SYNCHRONIZE);
        if (!host->gpu_frame_wake_timer) {
            host->gpu_frame_wake_timer = CreateWaitableTimerW(nullptr, FALSE, nullptr);
        }
        if (!host->gpu_frame_wake_timer) return;
    }

    const uint64_t wait_ns = earliest_ns > now ? earliest_ns - now : 1;
    const uint64_t due_100ns = std::max<uint64_t>(1, (wait_ns + 99) / 100);
    LARGE_INTEGER due = {};
    due.QuadPart = -static_cast<LONGLONG>(std::min<uint64_t>(due_100ns, LLONG_MAX));
    if (!SetWaitableTimer(host->gpu_frame_wake_timer, &due, 0, nullptr, nullptr, FALSE)) {
        CloseHandle(host->gpu_frame_wake_timer);
        host->gpu_frame_wake_timer = nullptr;
    }
}

static void gpuSurfaceDestroyFrameWakeTimer(Host *host) {
    if (!host || !host->gpu_frame_wake_timer) return;
    CancelWaitableTimer(host->gpu_frame_wake_timer);
    CloseHandle(host->gpu_frame_wake_timer);
    host->gpu_frame_wake_timer = nullptr;
}

/* The single frame-event emission: view state (nonblank verdict, sample
 * color, buffer geometry) is the payload, so one event serves frame
 * requests and present completions alike. */
static void gpuSurfaceEmitFrame(Host *host, NativeView &view, HWND hwnd) {
    /* The input's responding frame is THIS one; the follow-up schedule
     * (an armed animation re-requesting) returns to the minimized
     * heartbeat unless another input lands. */
    view.gpu_prompt_frame_pending = false;
    const bool force_full_repaint = view.gpu_force_full_repaint_pending;
    const double scale = gpuSurfaceScale(hwnd);
    double width = 0;
    double height = 0;
    if (!gpuSurfaceLogicalSize(view, hwnd, scale, &width, &height)) return;
    (void)syncGpuSurfaceGeometry(host, view, width, height, scale);
    gpuSurfaceAdvancePacingClock(view);

    view.gpu_frame_index += 1;
    /* Capture-and-clear before dispatch: the engine can synchronously
     * present its next packet while handling this event. Clearing after
     * dispatch would erase that new packet's timing stamps. */
    const uint64_t packet_decode_ns = view.gpu_packet_decode_ns;
    const uint64_t packet_draw_ns = view.gpu_packet_draw_ns;
    view.gpu_packet_decode_ns = 0;
    view.gpu_packet_draw_ns = 0;
    WindowsEvent event = {};
    event.kind = kGpuSurfaceFrame;
    event.width = width;
    event.height = height;
    event.scale = scale;
    event.frame_index = view.gpu_frame_index;
    event.timestamp_ns = gpuTimestampNs();
    event.frame_interval_ns = kGpuFrameIntervalNs;
    event.nonblank = view.gpu_nonblank;
    event.sample_color = view.gpu_sample_color;
    event.gpu_backend = view.gpu_backend;
    event.packet_decode_ns = packet_decode_ns;
    event.packet_draw_ns = packet_draw_ns;
    /* Heartbeat-paced completions are not latency endpoints: their
     * timestamp measures the deliberate minimized cadence, not a paint
     * — the runtime skips input-latency stamping for them. */
    event.occluded = gpuSurfaceOccludedPacingActive(host, view) ? 1 : 0;
    event.force_full_repaint = force_full_repaint ? 1 : 0;
    /* Clear immediately before the callback: presentation is synchronous
     * and a new loss reported during that dispatch must survive for the
     * next event. Geometry failure above keeps the recovery request armed. */
    view.gpu_force_full_repaint_pending = false;
    emitGpuSurfaceEvent(host, view, event);
}

/* Schedule the surface's next frame event on the frame-interval grid.
 * At most one emission is ever in flight; producers arriving while it
 * is queued fold into it. Always fires through the message loop — a
 * request lands mid engine dispatch and a synchronous emission would
 * re-enter the engine — and the pacing clock's grid stamping keeps the
 * message hop out of the period. The waitable timer supplies the precise
 * wake; SetTimer is only the compatibility fallback. */
static void gpuSurfaceScheduleFrameEmission(Host *host, NativeView &view) {
    if (!view.hwnd || view.gpu_emission_scheduled) return;
    const uint64_t now = gpuTimestampNs();
    /* Occluded surfaces (minimized or policy-hidden) pace on the
     * heartbeat, not the frame grid — see kGpuOccludedHeartbeatNs.
     * Exempt: an input's responding frame (external truth on its own
     * cadence; it cannot sustain a spin). Reveal re-arms the pending
     * timer at the grid delay (restore through the top-level WM_SIZE
     * handler, re-show through the show verb), so the long delay never
     * gates the return to full cadence. */
    const uint64_t pace_ns = (!view.gpu_prompt_frame_pending && gpuSurfaceOccludedPacingActive(host, view)) ? kGpuOccludedHeartbeatNs : kGpuFrameIntervalNs;
    uint64_t delay_ns = 0;
    if (view.gpu_last_emit_ns > 0 && now < view.gpu_last_emit_ns + pace_ns) {
        delay_ns = view.gpu_last_emit_ns + pace_ns - now;
    }
    const UINT delay_ms = (UINT)((delay_ns + 500000ull) / 1000000ull);
    view.gpu_emission_scheduled = true;
    (void)SetTimer(view.hwnd, kGpuEmitTimerId, delay_ms, nullptr);
    gpuSurfaceRefreshFrameWakeTimer(host);
}

/* WM_TIMER is generated only after higher-priority input/posted messages
 * have drained. A trackpad or high-rate wheel can therefore keep the
 * one-shot emit timer pending for hundreds of milliseconds even though the
 * frame deadline passed. The outer GetMessage loop calls this after EVERY
 * dispatched message: while the queue is busy, that dispatch becomes the
 * wake source; while it is idle, the existing timer wakes it. Emission stays
 * outside the platform callback that requested the frame, so the runtime is
 * never re-entered, and the existing single-flight/grid clock still owns
 * coalescing and pacing.
 *
 * Capture stable map keys before emitting. A frame callback may close its
 * own view (or another due view), so each key is re-resolved immediately
 * before use and no iterator/reference survives an engine callback. */
static void gpuSurfaceDrainDueFrameEmissions(Host *host) {
    if (!host || !host->running) return;
    const uint64_t now = gpuTimestampNs();
    std::vector<std::string> due_keys;
    for (const auto &entry : host->native_views) {
        const NativeView &view = entry.second;
        if (view.kind != kViewGpuSurface || !view.hwnd || !view.gpu_emission_scheduled) continue;
        const uint64_t pace_ns = (!view.gpu_prompt_frame_pending && gpuSurfaceOccludedPacingActive(host, view)) ? kGpuOccludedHeartbeatNs : kGpuFrameIntervalNs;
        if (view.gpu_last_emit_ns == 0 || now >= view.gpu_last_emit_ns + pace_ns) {
            due_keys.push_back(entry.first);
        }
    }
    for (const std::string &key : due_keys) {
        /* Emission enters application code synchronously. A preceding due
         * surface may have stopped the host, so never begin another callback
         * after shutdown/failure. */
        if (!host->running) return;
        auto found = host->native_views.find(key);
        if (found == host->native_views.end()) continue;
        NativeView &view = found->second;
        if (view.kind != kViewGpuSurface || !view.hwnd || !view.gpu_emission_scheduled) continue;
        const uint64_t current_ns = gpuTimestampNs();
        const uint64_t pace_ns = (!view.gpu_prompt_frame_pending && gpuSurfaceOccludedPacingActive(host, view)) ? kGpuOccludedHeartbeatNs : kGpuFrameIntervalNs;
        if (view.gpu_last_emit_ns > 0 && current_ns < view.gpu_last_emit_ns + pace_ns) continue;
        const HWND hwnd = view.hwnd;
        KillTimer(hwnd, kGpuEmitTimerId);
        view.gpu_emission_scheduled = false;
        gpuSurfaceEmitFrame(host, view, hwnd);
        if (!host->running) return;
    }
    gpuSurfaceRefreshFrameWakeTimer(host);
}

static void paintGpuSurface(NativeView &view, HWND hwnd, HDC dc) {
    if (view.gpu_bgra.empty() || view.gpu_buf_width <= 0 || view.gpu_buf_height <= 0) return;
    RECT rect = {};
    GetClientRect(hwnd, &rect);
    const int client_width = rect.right - rect.left;
    const int client_height = rect.bottom - rect.top;
    if (client_width <= 0 || client_height <= 0) return;

    BITMAPINFO info = {};
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = view.gpu_buf_width;
    /* Negative height marks the DIB as top-down, matching the renderer's
     * row order; BI_RGB 32bpp rows are B,G,R,X bytes (the present path
     * already swizzled from RGBA8). */
    info.bmiHeader.biHeight = -view.gpu_buf_height;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;

    if (client_width == view.gpu_buf_width && client_height == view.gpu_buf_height) {
        SetDIBitsToDevice(dc, 0, 0, view.gpu_buf_width, view.gpu_buf_height, 0, 0, 0, view.gpu_buf_height, view.gpu_bgra.data(), &info, DIB_RGB_COLORS);
        return;
    }
    /* Mid-resize frames where the buffer is stale stretch until the next
     * presented frame replaces them. */
    SetStretchBltMode(dc, HALFTONE);
    SetBrushOrgEx(dc, 0, 0, nullptr);
    StretchDIBits(dc, 0, 0, client_width, client_height, 0, 0, view.gpu_buf_width, view.gpu_buf_height, view.gpu_bgra.data(), &info, DIB_RGB_COLORS, SRCCOPY);
}

/* Preserve a complex Win32 update region as individual rectangles for the
 * Direct2D backing copy. PAINTSTRUCT.rcPaint is only the region's bounding
 * box, which would fuse two far-apart packet patches back into a nearly
 * window-sized blit. Packet presents contribute at most eight rectangles;
 * the larger fixed cap also handles ordinary system/exposure invalidations.
 * Pathological regions safely fall back to their bounding box. */
constexpr size_t kGpuPaintRegionRectCap = 64;

struct GpuPaintRegionData {
    RGNDATAHEADER header = {};
    RECT rects[kGpuPaintRegionRectCap] = {};
};

static_assert(offsetof(GpuPaintRegionData, rects) == sizeof(RGNDATAHEADER));

static size_t gpuSurfaceUpdateRegionRects(HWND hwnd, RECT *rects, size_t rect_cap) {
    if (!hwnd || !rects || rect_cap == 0) return 0;
    HRGN region = CreateRectRgn(0, 0, 0, 0);
    if (!region) return 0;
    const int region_kind = GetUpdateRgn(hwnd, region, FALSE);
    size_t count = 0;
    if (region_kind == SIMPLEREGION) {
        RECT bounds = {};
        if (GetRgnBox(region, &bounds) != NULLREGION) rects[count++] = bounds;
    } else if (region_kind == COMPLEXREGION) {
        const DWORD required = GetRegionData(region, 0, nullptr);
        if (required > 0 && required <= sizeof(GpuPaintRegionData)) {
            GpuPaintRegionData data;
            if (GetRegionData(region, static_cast<DWORD>(sizeof(data)), reinterpret_cast<RGNDATA *>(&data)) > 0 &&
                data.header.nCount > 0 && data.header.nCount <= rect_cap) {
                count = data.header.nCount;
                for (size_t index = 0; index < count; ++index) rects[index] = data.rects[index];
            }
        }
        if (count == 0) {
            RECT bounds = {};
            if (GetRgnBox(region, &bounds) != NULLREGION) rects[count++] = bounds;
        }
    }
    DeleteObject(region);
    return count;
}

static constexpr uint8_t compositePremultipliedChannel(uint8_t source, uint8_t source_alpha, uint8_t destination) {
    return static_cast<uint8_t>(source +
        (static_cast<uint32_t>(destination) * (255u - source_alpha) + 127u) / 255u);
}

static_assert(
    compositePremultipliedChannel(128, 128, 64) == 160 &&
    compositePremultipliedChannel(128, 128, 128) == 192,
    "premultiplied source-over must preserve destination contribution");

/* User32 excludes alpha-zero pixels before WM_NCHITTEST reaches a
 * per-pixel layered window. Keep the real WS_THICKFRAME resize bands at
 * the smallest nonzero alpha so they remain pointer targets without
 * making the transparent frame visibly opaque. Client pixels stay zero
 * until a canvas paints them, preserving intentional transparent holes.
 * click_through still wins in windowProc by returning HTTRANSPARENT. */
static constexpr uint8_t kTransparentResizeHitAlpha = 1;

static constexpr bool outsideTransparentClientBounds(
    int x,
    int y,
    int client_left,
    int client_top,
    int client_right,
    int client_bottom) {
    return x < client_left || x >= client_right || y < client_top || y >= client_bottom;
}

static_assert(
    outsideTransparentClientBounds(6, 100, 7, 7, 713, 513) &&
    !outsideTransparentClientBounds(7, 100, 7, 7, 713, 513),
    "the non-client resize band must stop exactly where the client begins");

static void seedTransparentResizeHitFrame(
    uint8_t *target,
    int outer_width,
    int outer_height,
    int client_left,
    int client_top,
    int client_right,
    int client_bottom) {
    const int left = std::max(0, std::min(outer_width, client_left));
    const int top = std::max(0, std::min(outer_height, client_top));
    const int right = std::max(left, std::min(outer_width, client_right));
    const int bottom = std::max(top, std::min(outer_height, client_bottom));
    const auto seed_span = [&](int y, int begin, int end) {
        for (int x = begin; x < end; ++x) {
            target[((size_t)y * (size_t)outer_width + (size_t)x) * 4 + 3] = kTransparentResizeHitAlpha;
        }
    };
    for (int y = 0; y < top; ++y) seed_span(y, 0, outer_width);
    for (int y = top; y < bottom; ++y) {
        seed_span(y, 0, left);
        seed_span(y, right, outer_width);
    }
    for (int y = bottom; y < outer_height; ++y) seed_span(y, 0, outer_width);
}

/* Per-pixel-alpha presentation for transparent top-level windows.
 * Layered windows do not compose child HWND redirection surfaces, so
 * blend every visible canvas's premultiplied BGRA buffer into one
 * outer-window DIB in native layer order and submit it atomically.
 * This happens before a deferred first show, which makes the first
 * visible frame both nonblank and alpha-correct. */
static bool presentTransparentWindow(Host *host, Window &window) {
    if (!host || !window.transparent || !window.hwnd) return false;
    RECT outer = {};
    if (!GetWindowRect(window.hwnd, &outer)) return false;
    const int outer_width = outer.right - outer.left;
    const int outer_height = outer.bottom - outer.top;
    if (outer_width <= 0 || outer_height <= 0) return false;
    RECT client = {};
    if (!GetClientRect(window.hwnd, &client)) return false;
    POINT client_origin = { client.left, client.top };
    if (!ClientToScreen(window.hwnd, &client_origin)) return false;
    const int client_left = client_origin.x - outer.left;
    const int client_top = client_origin.y - outer.top;
    const int client_right = client_left + (client.right - client.left);
    const int client_bottom = client_top + (client.bottom - client.top);

    BITMAPINFO target_info = {};
    target_info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    target_info.bmiHeader.biWidth = outer_width;
    target_info.bmiHeader.biHeight = -outer_height;
    target_info.bmiHeader.biPlanes = 1;
    target_info.bmiHeader.biBitCount = 32;
    target_info.bmiHeader.biCompression = BI_RGB;
    void *target_bits = nullptr;
    HDC screen = GetDC(nullptr);
    HDC memory = screen ? CreateCompatibleDC(screen) : nullptr;
    HBITMAP bitmap = screen ? CreateDIBSection(screen, &target_info, DIB_RGB_COLORS, &target_bits, nullptr, 0) : nullptr;
    if (!screen || !memory || !bitmap || !target_bits) {
        if (bitmap) DeleteObject(bitmap);
        if (memory) DeleteDC(memory);
        if (screen) ReleaseDC(nullptr, screen);
        return false;
    }
    memset(target_bits, 0, (size_t)outer_width * (size_t)outer_height * 4);
    uint8_t *target = reinterpret_cast<uint8_t *>(target_bits);
    if (window.resizable) {
        seedTransparentResizeHitFrame(
            target,
            outer_width,
            outer_height,
            client_left,
            client_top,
            client_right,
            client_bottom);
    }

    std::vector<NativeView *> surfaces;
    for (auto &entry : host->native_views) {
        NativeView &view = entry.second;
        if (view.window_id != window.id || view.kind != kViewGpuSurface ||
            !view.hwnd || !view.visible || view.gpu_bgra.empty()) continue;
        surfaces.push_back(&view);
    }
    std::sort(surfaces.begin(), surfaces.end(), [](const NativeView *a, const NativeView *b) {
        if (a->layer != b->layer) return a->layer < b->layer;
        return a->creation_order < b->creation_order;
    });

    for (const NativeView *view : surfaces) {
        RECT child = {};
        if (!GetWindowRect(view->hwnd, &child)) continue;
        const int child_width = child.right - child.left;
        const int child_height = child.bottom - child.top;
        if (child_width <= 0 || child_height <= 0) continue;
        POINT child_origin = { child.left, child.top };
        ScreenToClient(window.hwnd, &child_origin);
        const int content_x = client_origin.x - outer.left + child_origin.x;
        const int content_y = client_origin.y - outer.top + child_origin.y;

        for (int y = 0; y < child_height; ++y) {
            const int target_y = content_y + y;
            if (target_y < 0 || target_y >= outer_height) continue;
            const int source_y = (int)((int64_t)y * view->gpu_buf_height / child_height);
            for (int x = 0; x < child_width; ++x) {
                const int target_x = content_x + x;
                if (target_x < 0 || target_x >= outer_width) continue;
                const int source_x = (int)((int64_t)x * view->gpu_buf_width / child_width);
                const size_t source_offset = ((size_t)source_y * (size_t)view->gpu_buf_width + (size_t)source_x) * 4;
                const size_t target_offset = ((size_t)target_y * (size_t)outer_width + (size_t)target_x) * 4;
                const uint8_t *source_pixel = view->gpu_bgra.data() + source_offset;
                uint8_t *target_pixel = target + target_offset;
                /* Premultiplied source-over: src + dst * (1 - src.a).
                 * The channel sum is intrinsically <= 255 because both
                 * inputs obey the premultiplied invariant. */
                for (size_t channel = 0; channel < 4; channel++) {
                    target_pixel[channel] = compositePremultipliedChannel(
                        source_pixel[channel],
                        source_pixel[3],
                        target_pixel[channel]);
                }
            }
        }
    }

    HGDIOBJ previous = SelectObject(memory, bitmap);
    POINT destination = { outer.left, outer.top };
    SIZE size = { outer_width, outer_height };
    POINT source = { 0, 0 };
    BLENDFUNCTION blend = { AC_SRC_OVER, 0, 255, AC_SRC_ALPHA };
    const BOOL updated = UpdateLayeredWindow(window.hwnd, screen, &destination, &size, memory, &source, 0, &blend, ULW_ALPHA);
    SelectObject(memory, previous);
    DeleteObject(bitmap);
    DeleteDC(memory);
    ReleaseDC(nullptr, screen);
    return updated != FALSE;
}

/* The no-activate show verb for a window that may already be maximized
 * while hidden (an initial_maximized window before its first show, or a
 * maximized window a hide took off the glass). SW_SHOWNOACTIVATE shows
 * "in its most recent size and position" like SW_SHOWNORMAL, which
 * RESTORES a maximized window; SW_SHOWNA shows it in its current state.
 * A window that is not maximized keeps SW_SHOWNOACTIVATE, the passive
 * show every no-activate path used before. (SW_SHOW, the activating
 * show, keeps the current state either way.) */
static int passiveShowCommand(HWND hwnd) {
    return IsZoomed(hwnd) ? SW_SHOWNA : SW_SHOWNOACTIVATE;
}

/* Whether the launcher asked for this process's first window to start
 * minimized or hidden: a shortcut set to "Run: Minimized", `start /min`,
 * `Start-Process -WindowStyle Hidden`. */
static bool launcherAsksMinimizedOrHidden() {
    static const bool asks = [] {
        STARTUPINFOW info = {};
        info.cb = sizeof(info);
        GetStartupInfoW(&info);
        if ((info.dwFlags & STARTF_USESHOWWINDOW) == 0) return false;
        return info.wShowWindow == SW_HIDE || info.wShowWindow == SW_SHOWMINIMIZED || info.wShowWindow == SW_MINIMIZE ||
            info.wShowWindow == SW_SHOWMINNOACTIVE || info.wShowWindow == SW_FORCEMINIMIZE;
    }();
    return asks;
}

/* The activating show verb. SW_SHOW keeps a window's current state,
 * except on the process's FIRST show of a captioned, unowned top-level
 * window when the launcher passed STARTF_USESHOWWINDOW, which Explorer,
 * shortcuts, and ShellExecute always do (normally with SW_SHOWNORMAL):
 * Windows then replaces SW_SHOW and SW_SHOWNORMAL with
 * STARTUPINFO.wShowWindow, and SW_SHOWNORMAL restores a window that is
 * maximized while hidden. Measured: a saved-maximized window opened
 * maximized when started through CreateProcess and restored when started
 * through ShellExecute. A maximized window therefore shows with
 * SW_SHOWMAXIMIZED, which Windows does not replace — unless the launcher
 * asked to start minimized or hidden, which SW_SHOW leaves Windows to
 * apply as it does for every other window (Restore from minimized then
 * returns it to maximized). */
static int activatingShowCommand(HWND hwnd) {
    return IsZoomed(hwnd) && !launcherAsksMinimizedOrHidden() ? SW_SHOWMAXIMIZED : SW_SHOW;
}

static void showWindowImplicit(Window &window) {
    if (!window.hwnd || window.shown || window.policy_hidden) return;
    ShowWindow(window.hwnd, window.activate_on_show ? activatingShowCommand(window.hwnd) : passiveShowCommand(window.hwnd));
    window.shown = true;
    window.deferred_show_started_ms = 0;
    UpdateWindow(window.hwnd);
}

static void showDeferredWindowIfDeadlinePassed(Window &window) {
    if (!window.hwnd || window.shown || !window.show_on_first_present) return;
    const ULONGLONG elapsed_ms = GetTickCount64() - window.deferred_show_started_ms;
    if (elapsed_ms >= kDeferredShowDeadlineMs) showWindowImplicit(window);
}

/* Key names match shortcutKeyFromWParam (which mirrors the GTK/AppKit gpu
 * key set) plus the navigation keys the canvas text editor understands. */
static std::string gpuSurfaceKeyName(WPARAM wparam) {
    std::string key = shortcutKeyFromWParam(wparam);
    if (!key.empty()) return key;
    switch (wparam) {
        case VK_DELETE: return "delete";
        case VK_HOME: return "home";
        case VK_END: return "end";
        case VK_PRIOR: return "pageup";
        case VK_NEXT: return "pagedown";
        default: return std::string();
    }
}

static void gpuSurfaceCharInput(Host *host, NativeView &view, WPARAM wparam) {
    /* A keystroke a registered shortcut consumed never ALSO types: the
     * message loop translated its WM_CHAR(s) before the accelerator
     * could refuse them. The latch holds for the WHOLE translated burst
     * — one keystroke can post several UTF-16 units (ligature layouts,
     * surrogate pairs) — and is bounded by the message sequence, not a
     * count: the next WM_KEYDOWN or WM_KEYUP disarms it. */
    if (view.gpu_shortcut_ate_char) return;
    const WCHAR unit = (WCHAR)wparam;
    std::wstring wide;
    if (unit >= 0xD800 && unit <= 0xDBFF) {
        view.gpu_pending_high_surrogate = unit;
        return;
    }
    if (unit >= 0xDC00 && unit <= 0xDFFF) {
        if (!view.gpu_pending_high_surrogate) return;
        wide.push_back(view.gpu_pending_high_surrogate);
        view.gpu_pending_high_surrogate = 0;
        wide.push_back(unit);
    } else {
        view.gpu_pending_high_surrogate = 0;
        if (unit < 0x20 || unit == 0x7f) return;
        wide.push_back(unit);
    }
    /* Control/alt chords produce control characters or menu accelerators,
     * not text; mirror the GTK path, which skips text for modified keys.
     * EXCEPT AltGr: Windows raises Ctrl+Alt together for it, and an
     * AltGr-composed printable (AltGr+Q -> "@" on German layouts) IS
     * committed text — the one chord whose WM_CHAR must flow, or those
     * layouts lose the character entirely (an AltGr chord a shortcut
     * consumed was already discarded above). Win alone still gates. */
    const bool altgr = keyDown(VK_CONTROL) && keyDown(VK_MENU);
    if (!altgr && (keyDown(VK_CONTROL) || keyDown(VK_MENU))) return;
    if (keyDown(VK_LWIN) || keyDown(VK_RWIN)) return;
    const std::string text = narrow(wide);
    if (text.empty()) return;
    emitGpuSurfaceInput(host, view, kGpuInputTextInput, view.gpu_pointer_x, view.gpu_pointer_y, 0, 0, 0, "", text.c_str(), gpuModifierFlags());
}

static LRESULT CALLBACK gpuSurfaceProc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam) {
    Host *host = reinterpret_cast<Host *>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    NativeView *view = gpuSurfaceViewForHwnd(host, hwnd);
    if (!view) return DefWindowProcW(hwnd, message, wparam, lparam);
    const double scale = gpuSurfaceScale(hwnd);
    switch (message) {
        case WM_TIMER:
            if (wparam == kGpuFrameTimerId) {
                /* Placeholder pump: arm the scheduler until the first
                 * present lands, then retire (SetTimer repeats until
                 * KillTimer). */
                if (view->gpu_presented) {
                    KillTimer(hwnd, kGpuFrameTimerId);
                    return 0;
                }
                gpuSurfaceScheduleFrameEmission(host, *view);
                return 0;
            }
            if (wparam == kGpuEmitTimerId) {
                /* The one scheduled emission fires: one-shot semantics
                 * (KillTimer before the emit — SetTimer timers repeat),
                 * and the scheduled flag clears BEFORE emitting so the
                 * emission's engine dispatch can re-arm the scheduler. */
                KillTimer(hwnd, kGpuEmitTimerId);
                view->gpu_emission_scheduled = false;
                gpuSurfaceEmitFrame(host, *view, hwnd);
                if (host->running) gpuSurfaceRefreshFrameWakeTimer(host);
                return 0;
            }
            break;
        case WM_PAINT: {
            RECT paint_rects[kGpuPaintRegionRectCap] = {};
            size_t paint_rect_count = gpuSurfaceUpdateRegionRects(
                hwnd, paint_rects, kGpuPaintRegionRectCap);
            PAINTSTRUCT paint = {};
            HDC dc = BeginPaint(hwnd, &paint);
            if (dc) {
                if (view->gpu_surface && view->gpu_surface->hasContent()) {
                    if (paint_rect_count == 0 && !IsRectEmpty(&paint.rcPaint)) {
                        paint_rects[0] = paint.rcPaint;
                        paint_rect_count = 1;
                    }
                    if (!view->gpu_surface->paint(paint_rects, paint_rect_count)) {
                        /* Direct2D resource loss invalidates the retained
                         * backing. Wake the runtime and explicitly force a
                         * full packet: an unchanged scene would otherwise
                         * plan an idle frame and never call the presenter. */
                        view->gpu_force_full_repaint_pending = true;
                        view->gpu_prompt_frame_pending = true;
                        gpuSurfaceScheduleFrameEmission(host, *view);
                    }
                } else {
                    paintGpuSurface(*view, hwnd, dc);
                }
                /* Hidden-titlebar parents: yield the caption-button
                 * cluster back to the DWM (see the helper's comment). */
                punchHiddenCaptionButtonHole(host, *view, hwnd, dc);
            }
            EndPaint(hwnd, &paint);
            return 0;
        }
        case WM_ERASEBKGND:
            return 1;
        case WM_NCHITTEST: {
            /* This child covers the parent's whole client area, so the
             * parent's WM_NCHITTEST — where the hidden-titlebar caption
             * behavior lives — is only ever consulted where this child
             * answers HTTRANSPARENT. Hand back exactly the zones that
             * belong to the window, not the canvas: the top resize band
             * (the custom WM_NCCALCSIZE moved the top frame INSIDE the
             * client), the DWM caption-button cluster, and the markup's
             * window-drag regions minus their press-claiming exclusions.
             * Everything else stays HTCLIENT and flows into the canvas
             * input pipeline unchanged. */
            Window *chrome_window = nullptr;
            if (host) {
                auto found = host->windows.find(view->window_id);
                if (found != host->windows.end() && found->second.hwnd && windowUsesHiddenTitlebar(found->second)) chrome_window = &found->second;
            }
            if (!chrome_window) break;
            POINT point = { (int)(short)LOWORD(lparam), (int)(short)HIWORD(lparam) };
            ScreenToClient(chrome_window->hwnd, &point);
            if (topResizeBandHit(*chrome_window, point) != HTNOWHERE) return HTTRANSPARENT;
            RECT cluster = {};
            if (captionButtonsClientRect(chrome_window->hwnd, &cluster) && PtInRect(&cluster, point)) return HTTRANSPARENT;
            if (windowDragRegionHit(host, *chrome_window, point)) return HTTRANSPARENT;
            break;
        }
        case WM_SIZE: {
            double width = 0;
            double height = 0;
            if (gpuSurfaceLogicalSize(*view, hwnd, scale, &width, &height)) {
                (void)syncGpuSurfaceGeometry(host, *view, width, height, scale);
            }
            return 0;
        }
        case WM_LBUTTONDOWN:
        case WM_RBUTTONDOWN:
        case WM_MBUTTONDOWN: {
            SetFocus(hwnd);
            SetCapture(hwnd);
            const double x = (double)(short)LOWORD(lparam) / scale;
            const double y = (double)(short)HIWORD(lparam) / scale;
            view->gpu_pointer_down = 1;
            view->gpu_pointer_x = x;
            view->gpu_pointer_y = y;
            const int button = message == WM_LBUTTONDOWN ? 0 : message == WM_RBUTTONDOWN ? 1 : 2;
            emitGpuSurfaceInput(host, *view, kGpuInputPointerDown, x, y, button, 0, 0, "", "", gpuModifierFlags());
            return 0;
        }
        case WM_LBUTTONUP:
        case WM_RBUTTONUP:
        case WM_MBUTTONUP: {
            const double x = (double)(short)LOWORD(lparam) / scale;
            const double y = (double)(short)HIWORD(lparam) / scale;
            view->gpu_pointer_down = 0;
            view->gpu_pointer_x = x;
            view->gpu_pointer_y = y;
            const int button = message == WM_LBUTTONUP ? 0 : message == WM_RBUTTONUP ? 1 : 2;
            emitGpuSurfaceInput(host, *view, kGpuInputPointerUp, x, y, button, 0, 0, "", "", gpuModifierFlags());
            if (GetCapture() == hwnd) ReleaseCapture();
            return 0;
        }
        case WM_MOUSEMOVE: {
            /* Win32 only reports the pointer LEAVING the client area on
             * request: arm TME_LEAVE once per hover session so the
             * WM_MOUSELEAVE below can retire hover state (washes, hover
             * Msgs, tooltip intent) the way the AppKit host's
             * mouseExited does. */
            if (!view->gpu_mouse_tracking) {
                TRACKMOUSEEVENT track = {};
                track.cbSize = sizeof(track);
                track.dwFlags = TME_LEAVE;
                track.hwndTrack = hwnd;
                if (TrackMouseEvent(&track)) view->gpu_mouse_tracking = 1;
            }
            const double x = (double)(short)LOWORD(lparam) / scale;
            const double y = (double)(short)HIWORD(lparam) / scale;
            view->gpu_pointer_x = x;
            view->gpu_pointer_y = y;
            const int kind = view->gpu_pointer_down ? kGpuInputPointerDrag : kGpuInputPointerMove;
            emitGpuSurfaceInput(host, *view, kind, x, y, 0, 0, 0, "", "", gpuModifierFlags());
            return 0;
        }
        case WM_MOUSELEAVE: {
            view->gpu_mouse_tracking = 0;
            /* The pointer left the client area without a press in
             * flight: the window-leave edge, reported as the same
             * pointer cancel a capture loss emits. A captured drag
             * keeps receiving moves outside the window and settles
             * through its own up/capture-change instead. One
             * exception: in-canvas window-drag regions answer
             * WM_NCHITTEST with HTTRANSPARENT (the parent drags), so
             * the OS reports a "leave" the moment the cursor enters
             * one while it still sits over this canvas. That hand-off
             * is recognized by BOTH tests below - the cursor is still
             * geometrically inside our rectangle AND the window now
             * owning the point is one of our own ancestors (hit-test
             * transparency forwards to the parent chain). A cursor
             * inside our rectangle but owned by a SIBLING child (an
             * overlapping WebView pane) is a genuine departure and
             * must cancel, or hover strands until a later move. */
            if (!view->gpu_pointer_down) {
                POINT screen = {};
                bool suppressed = false;
                if (GetCursorPos(&screen)) {
                    POINT client = screen;
                    RECT rect = {};
                    if (ScreenToClient(hwnd, &client) && GetClientRect(hwnd, &rect) && PtInRect(&rect, client)) {
                        const HWND owner = WindowFromPoint(screen);
                        for (HWND walk = GetParent(hwnd); walk; walk = GetParent(walk)) {
                            if (walk == owner) {
                                suppressed = true;
                                break;
                            }
                        }
                    }
                }
                if (!suppressed) {
                    emitGpuSurfaceInput(host, *view, kGpuInputPointerCancel, view->gpu_pointer_x, view->gpu_pointer_y, 0, 0, 0, "", "", gpuModifierFlags());
                }
            }
            return 0;
        }
        case WM_CAPTURECHANGED:
            if (view->gpu_pointer_down) {
                view->gpu_pointer_down = 0;
                emitGpuSurfaceInput(host, *view, kGpuInputPointerCancel, view->gpu_pointer_x, view->gpu_pointer_y, 0, 0, 0, "", "", gpuModifierFlags());
            }
            break;
        case WM_MOUSEWHEEL:
        case WM_MOUSEHWHEEL: {
            POINT point = { (int)(short)LOWORD(lparam), (int)(short)HIWORD(lparam) };
            ScreenToClient(hwnd, &point);
            const double x = (double)point.x / scale;
            const double y = (double)point.y / scale;
            view->gpu_pointer_x = x;
            view->gpu_pointer_y = y;
            /* One wheel notch scrolls 40 logical units, the cadence the GTK
             * host uses; forward wheel rotation (positive Win32 delta) means
             * scroll up, which the shared input semantics express as a
             * negative delta_y. */
            const int wheel_delta = (short)HIWORD(wparam);
            const double delta = (double)wheel_delta / (double)WHEEL_DELTA * 40.0;
            const double delta_x = message == WM_MOUSEHWHEEL ? delta : 0;
            const double delta_y = message == WM_MOUSEWHEEL ? -delta : 0;
            // Precision touchpads can send fractional wheel deltas; keep
            // those on the smooth scroll path while full notches stop on arrival.
            const int input_kind = wheel_delta % WHEEL_DELTA == 0 ? kGpuInputDetentedScroll : kGpuInputScroll;
            emitGpuSurfaceInput(host, *view, input_kind, x, y, 0, delta_x, delta_y, "", "", gpuModifierFlags());
            return 0;
        }
        case WM_KEYDOWN:
        case WM_SYSKEYDOWN: {
            /* A fresh keystroke re-disarms the one-shot: a shortcut that
             * translated to no WM_CHAR (F-keys) must not leave it armed
             * to eat a later ordinary character. */
            view->gpu_shortcut_ate_char = false;
            if (emitShortcutForHwnd(host, GetAncestor(hwnd, GA_ROOT), wparam)) {
                /* The keystroke was consumed as a shortcut; its
                 * already-translated WM_CHAR (posted by the message
                 * loop's TranslateMessage before this dispatch) must
                 * not ALSO type — one keystroke, one action. */
                view->gpu_shortcut_ate_char = true;
                return 0;
            }
            const std::string key = gpuSurfaceKeyName(wparam);
            if (!key.empty()) {
                emitGpuSurfaceInput(host, *view, kGpuInputKeyDown, view->gpu_pointer_x, view->gpu_pointer_y, 0, 0, 0, key.c_str(), "", gpuModifierFlags());
            }
            break;
        }
        case WM_KEYUP:
        case WM_SYSKEYUP: {
            /* The shortcut keystroke's translated burst ended with its
             * release: disarm the char latch (see gpuSurfaceCharInput). */
            view->gpu_shortcut_ate_char = false;
            const std::string key = gpuSurfaceKeyName(wparam);
            if (!key.empty()) {
                emitGpuSurfaceInput(host, *view, kGpuInputKeyUp, view->gpu_pointer_x, view->gpu_pointer_y, 0, 0, 0, key.c_str(), "", gpuModifierFlags());
            }
            break;
        }
        case WM_CHAR:
            gpuSurfaceCharInput(host, *view, wparam);
            return 0;
        case WM_IME_SETCONTEXT:
            /* Keep the IME's candidate list but suppress its floating
             * composition window: the canvas renders the preedit inline
             * from ime_set_composition events, like the other hosts. */
            return DefWindowProcW(hwnd, message, wparam, lparam & ~(LPARAM)ISC_SHOWUICOMPOSITIONWINDOW);
        case WM_IME_STARTCOMPOSITION:
            /* No event: the shared contract has no explicit start —
             * the first ime_set_composition opens the composition.
             * Returning without DefWindowProc keeps the IME's default
             * composition window from being created. */
            return 0;
        case WM_IME_COMPOSITION:
            gpuSurfaceImeComposition(host, *view, hwnd, lparam);
            /* Fully handled: DefWindowProc would have the IME synthesize
             * WM_CHARs for GCS_RESULTSTR, double-inserting the commit. */
            return 0;
        case WM_IME_CHAR:
            /* Commits already travel through the GCS_RESULTSTR path;
             * letting DefWindowProc translate WM_IME_CHAR into WM_CHAR
             * would insert them twice. */
            return 0;
        case WM_IME_ENDCOMPOSITION:
            /* A composition that ends while preedit is still pending was
             * cancelled (focus loss, Escape); a committed one already
             * cleared the preedit in the GCS_RESULTSTR path. */
            if (!view->gpu_ime_preedit.empty()) {
                view->gpu_ime_preedit.clear();
                emitGpuSurfaceTextInput(host, *view, kGpuInputImeCancelComposition, std::string(), false, 0);
            }
            return 0;
        case WM_KILLFOCUS:
            /* Mirror AppKit (unmarkText on resign) and GTK (focus-out
             * resets the IM context): composition cannot outlive focus. */
            if (!view->gpu_ime_preedit.empty()) {
                view->gpu_ime_preedit.clear();
                emitGpuSurfaceTextInput(host, *view, kGpuInputImeCancelComposition, std::string(), false, 0);
            }
            break;
        case WM_GETDLGCODE:
            return DLGC_WANTALLKEYS | DLGC_WANTCHARS | DLGC_WANTARROWS;
    }
    return DefWindowProcW(hwnd, message, wparam, lparam);
}

static const wchar_t *gpuSurfaceClassName(Host *host) {
    static bool registered = false;
    if (!registered) {
        WNDCLASSEXW wc = {};
        wc.cbSize = sizeof(wc);
        wc.style = CS_HREDRAW | CS_VREDRAW;
        wc.lpfnWndProc = gpuSurfaceProc;
        wc.hInstance = host->instance;
        wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
        wc.lpszClassName = L"NativeSdkGpuSurface";
        registered = RegisterClassExW(&wc) != 0;
    }
    return L"NativeSdkGpuSurface";
}

/* ---------------------------------------------------------------- audio
 *
 * Backend: the Media Foundation MEDIA SESSION — IMFMediaSession driving
 * a source-resolver media source into the Streaming Audio Renderer.
 * The choice, weighed against the alternatives that ship with Windows
 * 10/11: MFPlay (IMFPMediaPlayer) is deprecated and off the table;
 * Source Reader + WASAPI means hand-rolling decode, resampling, device
 * buffering, and a presentation clock — hundreds of lines to rebuild
 * what the session already is; the session gives local MP3 decode, HTTP(S)
 * progressive streaming (audible before the download finishes, with
 * honest MEBufferingStarted/Stopped signals), pause/resume, sample-
 * accurate seek, per-stream volume, duration, and natural-end events in
 * one in-box object graph (mf.dll + mfplat.dll, no external
 * dependencies).
 *
 * Contract mirror of the macOS host: one player for the whole app; URL
 * sources resolve verified-cache-first, then stream while a PARALLEL
 * WinHTTP download fills the cache (part file beside the final name,
 * size-verified against the manifest, atomic same-directory rename —
 * a partial file never occupies the cache name, even across a crash);
 * LOADED is asynchronous (topology ready), position ticks ride a 500 ms
 * timer armed only while playing, completion and failure are single
 * terminal reports. Media Foundation callbacks land on its worker
 * threads; everything they learn crosses to the message loop as a
 * distilled kAudioSessionMessage PostMessage, the same marshalling the
 * wake path uses, so all host state stays loop-thread-owned. */

constexpr int kAudioEventLoaded = 0;
constexpr int kAudioEventPosition = 1;
constexpr int kAudioEventCompleted = 2;
constexpr int kAudioEventFailed = 3;
constexpr int kAudioEventSpectrum = 4;

/* Distilled session notes (kAudioSessionMessage wparam); lparam carries
 * the generation the note belongs to. */
constexpr WPARAM kAudioNoteSourceResolved = 1;
constexpr WPARAM kAudioNoteSourceFailed = 2;
constexpr WPARAM kAudioNoteTopologyReady = 3;
constexpr WPARAM kAudioNoteStarted = 4;
constexpr WPARAM kAudioNoteEnded = 5;
constexpr WPARAM kAudioNoteBufferingStarted = 6;
constexpr WPARAM kAudioNoteBufferingStopped = 7;
constexpr WPARAM kAudioNoteError = 8;

/* Position tick on the loop window, outside the app-timer id range; 500 ms is the shared coarse cadence (macOS and the null
 * platform tick the same), so frame-clock scrubber interpolation
 * behaves identically across hosts. */
constexpr UINT_PTR kAudioPositionTimerId = 0x3000;
constexpr UINT kAudioPositionIntervalMs = 500;

/* Spectrum emission cadence: ~25 Hz is the shared coarse analysis
 * cadence every host that can reach the player's PCM emits at, fast
 * enough for honest bar motion and far below any rate that would
 * matter to the event channel. The capture thread paces itself to this
 * interval and posts kAudioSpectrumMessage each beat. */
constexpr UINT kAudioSpectrumIntervalMs = 40;

/* IMFMediaSession::Start's time-format argument: GUID_NULL means
 * 100-nanosecond units. Defined locally like the WIC GUIDs. */
static const GUID kNativeSdkAudioTimeFormat = { 0, 0, 0, { 0, 0, 0, 0, 0, 0, 0, 0 } };

/* One-time Media Foundation bring-up on the loop thread. COM and MF stay
 * up for the process lifetime: retired sessions finish closing on Media
 * Foundation worker threads, so pairing MFShutdown with host destroy
 * would race their teardown; the OS reclaims both at process exit. */
static bool audioEnsureMediaFoundation() {
    static bool attempted = false;
    static bool ready = false;
    if (attempted) return ready;
    attempted = true;
    /* S_FALSE (already initialized) and RPC_E_CHANGED_MODE (an MTA is
     * already active) both leave a usable COM state for MF. */
    (void)CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
    ready = SUCCEEDED(MFStartup(MF_VERSION, MFSTARTUP_FULL));
    return ready;
}

/* Pumps one media session's event queue on Media Foundation worker
 * threads and posts distilled notes to the message loop. Owns its own
 * reference plus one on the session and source; MESessionClosed (the
 * handshake audioReleaseSession starts with Close) shuts the pipeline
 * down right here — Shutdown is thread-safe — and retires the pump.
 * Stale generations are filtered on the loop side, so a retired
 * session's stragglers are inert. */
struct AudioSessionEventForwarder final : public IMFAsyncCallback {
    LONG refs = 1;
    IMFMediaSession *session = nullptr;
    IMFMediaSource *source = nullptr;
    HWND hwnd = nullptr;
    uint64_t generation = 0;

    AudioSessionEventForwarder(IMFMediaSession *session_in, IMFMediaSource *source_in, HWND hwnd_in, uint64_t generation_in)
        : session(session_in), source(source_in), hwnd(hwnd_in), generation(generation_in) {
        session->AddRef();
        source->AddRef();
    }
    ~AudioSessionEventForwarder() {
        session->Release();
        source->Release();
    }
    AudioSessionEventForwarder(const AudioSessionEventForwarder &) = delete;
    AudioSessionEventForwarder &operator=(const AudioSessionEventForwarder &) = delete;

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void **out) override {
        if (!out) return E_POINTER;
        if (riid == IID_IUnknown || riid == kNativeSdkIID_IMFAsyncCallback) {
            *out = static_cast<IMFAsyncCallback *>(this);
            AddRef();
            return S_OK;
        }
        *out = nullptr;
        return E_NOINTERFACE;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return (ULONG)InterlockedIncrement(&refs); }
    ULONG STDMETHODCALLTYPE Release() override {
        LONG value = InterlockedDecrement(&refs);
        if (value == 0) delete this;
        return (ULONG)value;
    }
    HRESULT STDMETHODCALLTYPE GetParameters(DWORD *, DWORD *) override { return E_NOTIMPL; }

    HRESULT STDMETHODCALLTYPE Invoke(IMFAsyncResult *result) override {
        IMFMediaEvent *event = nullptr;
        if (FAILED(session->EndGetEvent(result, &event)) || !event) {
            retire();
            return S_OK;
        }
        MediaEventType type = MEUnknown;
        event->GetType(&type);
        HRESULT status = S_OK;
        event->GetStatus(&status);
        if (type == MESessionClosed) {
            event->Release();
            retire();
            return S_OK;
        }
        WPARAM note = 0;
        if (FAILED(status) || type == MEError) {
            note = kAudioNoteError;
        } else if (type == MESessionTopologyStatus) {
            UINT32 topology_status = 0;
            if (SUCCEEDED(event->GetUINT32(MF_EVENT_TOPOLOGY_STATUS, &topology_status)) && topology_status == MF_TOPOSTATUS_READY) {
                note = kAudioNoteTopologyReady;
            }
        } else if (type == MESessionStarted) {
            note = kAudioNoteStarted;
        } else if (type == MESessionEnded) {
            note = kAudioNoteEnded;
        } else if (type == MEBufferingStarted) {
            note = kAudioNoteBufferingStarted;
        } else if (type == MEBufferingStopped) {
            note = kAudioNoteBufferingStopped;
        }
        event->Release();
        /* A destroyed window makes this a harmless no-op. */
        if (note != 0) PostMessageW(hwnd, kAudioSessionMessage, note, (LPARAM)generation);
        if (FAILED(session->BeginGetEvent(this, nullptr))) retire();
        return S_OK;
    }

    void retire() {
        source->Shutdown();
        session->Shutdown();
        Release();
    }
};

/* Completes an asynchronous URL source resolution on a Media Foundation
 * worker thread. The source goes into its load's mailbox and a note goes
 * to the loop window; nothing here touches host state. A closed mailbox
 * (the playback was replaced or stopped mid-resolve) means the source is
 * shut down right here instead. */
struct AudioSourceResolveForwarder final : public IMFAsyncCallback {
    LONG refs = 1;
    IMFSourceResolver *resolver = nullptr;
    std::shared_ptr<AudioSourceMailbox> mailbox;
    HWND hwnd = nullptr;
    uint64_t generation = 0;

    AudioSourceResolveForwarder(IMFSourceResolver *resolver_in, std::shared_ptr<AudioSourceMailbox> mailbox_in, HWND hwnd_in, uint64_t generation_in)
        : resolver(resolver_in), mailbox(std::move(mailbox_in)), hwnd(hwnd_in), generation(generation_in) {
        resolver->AddRef();
    }
    ~AudioSourceResolveForwarder() { resolver->Release(); }
    AudioSourceResolveForwarder(const AudioSourceResolveForwarder &) = delete;
    AudioSourceResolveForwarder &operator=(const AudioSourceResolveForwarder &) = delete;

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void **out) override {
        if (!out) return E_POINTER;
        if (riid == IID_IUnknown || riid == kNativeSdkIID_IMFAsyncCallback) {
            *out = static_cast<IMFAsyncCallback *>(this);
            AddRef();
            return S_OK;
        }
        *out = nullptr;
        return E_NOINTERFACE;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return (ULONG)InterlockedIncrement(&refs); }
    ULONG STDMETHODCALLTYPE Release() override {
        LONG value = InterlockedDecrement(&refs);
        if (value == 0) delete this;
        return (ULONG)value;
    }
    HRESULT STDMETHODCALLTYPE GetParameters(DWORD *, DWORD *) override { return E_NOTIMPL; }

    HRESULT STDMETHODCALLTYPE Invoke(IMFAsyncResult *result) override {
        MF_OBJECT_TYPE type = MF_OBJECT_INVALID;
        IUnknown *object = nullptr;
        HRESULT hr = resolver->EndCreateObjectFromURL(result, &type, &object);
        IMFMediaSource *source = nullptr;
        if (SUCCEEDED(hr) && object) object->QueryInterface(kNativeSdkIID_IMFMediaSource, reinterpret_cast<void **>(&source));
        if (object) object->Release();
        bool open = false;
        bool kept = false;
        {
            std::lock_guard<std::mutex> guard(mailbox->mutex);
            open = mailbox->open;
            if (open && source) {
                /* Reference transferred to the mailbox. */
                mailbox->source = source;
                kept = true;
            }
        }
        if (!kept && source) {
            source->Shutdown();
            source->Release();
        }
        /* A destroyed loop window makes this a harmless no-op; a kept
         * source then stays in the mailbox, which teardown closes. */
        if (open) PostMessageW(hwnd, kAudioSessionMessage, kept ? kAudioNoteSourceResolved : kAudioNoteSourceFailed, (LPARAM)generation);
        return S_OK;
    }
};

static uint64_t audioFileSize(const std::wstring &path, bool *exists) {
    *exists = false;
    WIN32_FILE_ATTRIBUTE_DATA data = {};
    if (!GetFileAttributesExW(path.c_str(), GetFileExInfoStandard, &data)) return 0;
    if (data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) return 0;
    *exists = true;
    return ((uint64_t)data.nFileSizeHigh << 32) | (uint64_t)data.nFileSizeLow;
}

static void audioCreateParentDirectories(const std::wstring &path) {
    size_t slash = path.find_last_of(L"/\\");
    if (slash == std::wstring::npos || slash == 0) return;
    std::wstring directory = path.substr(0, slash);
    for (wchar_t &ch : directory) {
        if (ch == L'/') ch = L'\\';
    }
    SHCreateDirectoryExW(nullptr, directory.c_str(), nullptr);
}

/* One GET into the part file, cancellable between reads. Only a 200
 * installs bytes — an error page must never masquerade as a track. */
static bool audioHttpDownload(const std::string &url, const std::wstring &part_path, const std::shared_ptr<AudioDownloadCancel> &cancel) {
    std::wstring url_wide = widen(url);
    wchar_t host_name[256] = {};
    wchar_t url_path[2048] = {};
    wchar_t url_extra[1024] = {};
    URL_COMPONENTS parts = {};
    parts.dwStructSize = sizeof(parts);
    parts.lpszHostName = host_name;
    parts.dwHostNameLength = ARRAYSIZE(host_name) - 1;
    parts.lpszUrlPath = url_path;
    parts.dwUrlPathLength = ARRAYSIZE(url_path) - 1;
    parts.lpszExtraInfo = url_extra;
    parts.dwExtraInfoLength = ARRAYSIZE(url_extra) - 1;
    if (!WinHttpCrackUrl(url_wide.c_str(), (DWORD)url_wide.size(), 0, &parts)) return false;
    const bool secure = parts.nScheme == INTERNET_SCHEME_HTTPS;
    if (!secure && parts.nScheme != INTERNET_SCHEME_HTTP) return false;
    std::wstring object = std::wstring(url_path) + url_extra;
    if (object.empty()) object = L"/";

    bool ok = false;
    HINTERNET session = WinHttpOpen(L"native-sdk-audio-cache", WINHTTP_ACCESS_TYPE_DEFAULT_PROXY, WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
    HINTERNET connection = session ? WinHttpConnect(session, host_name, parts.nPort, 0) : nullptr;
    HINTERNET request = connection ? WinHttpOpenRequest(connection, L"GET", object.c_str(), nullptr, WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, secure ? WINHTTP_FLAG_SECURE : 0) : nullptr;
    HANDLE file = INVALID_HANDLE_VALUE;
    do {
        if (!request) break;
        if (!WinHttpSendRequest(request, WINHTTP_NO_ADDITIONAL_HEADERS, 0, WINHTTP_NO_REQUEST_DATA, 0, 0, 0)) break;
        if (!WinHttpReceiveResponse(request, nullptr)) break;
        DWORD status_code = 0;
        DWORD status_size = sizeof(status_code);
        if (!WinHttpQueryHeaders(request, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, WINHTTP_HEADER_NAME_BY_INDEX, &status_code, &status_size, WINHTTP_NO_HEADER_INDEX)) break;
        if (status_code != 200) break;
        file = CreateFileW(part_path.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
        if (file == INVALID_HANDLE_VALUE) break;
        std::vector<uint8_t> buffer(64 * 1024);
        for (;;) {
            if (cancel->cancelled.load()) break;
            DWORD read = 0;
            if (!WinHttpReadData(request, buffer.data(), (DWORD)buffer.size(), &read)) break;
            if (read == 0) {
                ok = true;
                break;
            }
            DWORD written = 0;
            if (!WriteFile(file, buffer.data(), read, &written, nullptr) || written != read) break;
        }
    } while (false);
    if (file != INVALID_HANDLE_VALUE) CloseHandle(file);
    if (request) WinHttpCloseHandle(request);
    if (connection) WinHttpCloseHandle(connection);
    if (session) WinHttpCloseHandle(session);
    return ok && !cancel->cancelled.load();
}

/* The cache fill is a PARALLEL download, not a tee off the session's own
 * network source: a partially buffered stream must never masquerade as a
 * cache entry. One extra request on a track's first (uncached) play buys
 * a stock streaming path and a cache whose entries are whole files by
 * construction: downloaded beside the final name, size-verified against
 * the manifest, and renamed into place — a same-directory rename, so a
 * partial file never occupies the cache name even across a crash.
 * Detached thread, file and network work only, never host state; a
 * failed or cancelled download simply leaves no cache entry (the next
 * play streams again). */
static void audioCacheDownloadThread(std::string url, std::wstring cache_path, uint64_t expected_bytes, std::shared_ptr<AudioDownloadCancel> cancel) {
    audioCreateParentDirectories(cache_path);
    std::wstring part_path = cache_path + L".part";
    DeleteFileW(part_path.c_str());
    if (!audioHttpDownload(url, part_path, cancel)) {
        DeleteFileW(part_path.c_str());
        return;
    }
    bool exists = false;
    const uint64_t size = audioFileSize(part_path, &exists);
    if (!exists || (expected_bytes != 0 && size != expected_bytes)) {
        /* Truncated or wrong content: never installed. */
        DeleteFileW(part_path.c_str());
        return;
    }
    DeleteFileW(cache_path.c_str());
    if (!MoveFileExW(part_path.c_str(), cache_path.c_str(), MOVEFILE_REPLACE_EXISTING)) {
        DeleteFileW(part_path.c_str());
    }
}

/* Live position off the session's presentation clock (fetched lazily —
 * the clock exists once a topology is set). 100 ns units to ms. */
static uint64_t audioPositionMs(AudioState &audio) {
    if (!audio.session) return 0;
    if (!audio.clock) {
        IMFClock *clock = nullptr;
        if (SUCCEEDED(audio.session->GetClock(&clock)) && clock) {
            clock->QueryInterface(kNativeSdkIID_IMFPresentationClock, reinterpret_cast<void **>(&audio.clock));
            clock->Release();
        }
    }
    if (!audio.clock) return 0;
    MFTIME time = 0;
    if (FAILED(audio.clock->GetTime(&time)) || time < 0) return 0;
    return (uint64_t)time / 10000ull;
}

static void audioEmitReport(Host *host, int kind, uint64_t position_ms, uint64_t duration_ms, int playing, int buffering) {
    if (!host || !host->callback) return;
    WindowsEvent event = {};
    event.kind = kAudio;
    event.audio_kind = kind;
    event.audio_position_ms = position_ms;
    event.audio_duration_ms = duration_ms;
    event.audio_playing = playing;
    event.audio_buffering = buffering;
    event.timestamp_ns = gpuTimestampNs();
    host->callback(host->callback_context, &event);
}

static void audioEmitEvent(Host *host, int kind) {
    AudioState &audio = host->audio;
    audioEmitReport(host, kind, audioPositionMs(audio), audio.duration_ms, audio.playing ? 1 : 0, audio.buffering ? 1 : 0);
}

/* SPECTRUM report: the band snapshot plus the same live transport
 * readout a position tick carries, so a consumer can bind bars and
 * scrubber off one event. */
static void audioEmitSpectrum(Host *host, const uint8_t bands[kAudioSpectrumBandCount]) {
    if (!host || !host->callback) return;
    AudioState &audio = host->audio;
    WindowsEvent event = {};
    event.kind = kAudio;
    event.audio_kind = kAudioEventSpectrum;
    event.audio_position_ms = audioPositionMs(audio);
    event.audio_duration_ms = audio.duration_ms;
    event.audio_playing = audio.playing ? 1 : 0;
    event.audio_buffering = audio.buffering ? 1 : 0;
    event.timestamp_ns = gpuTimestampNs();
    memcpy(event.audio_bands, bands, kAudioSpectrumBandCount);
    host->callback(host->callback_context, &event);
}

static void audioStopPositionTimer(Host *host) {
    AudioState &audio = host->audio;
    if (audio.position_timer_armed && audio.timer_hwnd) KillTimer(audio.timer_hwnd, kAudioPositionTimerId);
    audio.position_timer_armed = false;
    audio.timer_hwnd = nullptr;
}

static void audioStartPositionTimer(Host *host) {
    AudioState &audio = host->audio;
    if (audio.position_timer_armed) return;
    HWND hwnd = loopWindow(host);
    if (!hwnd) return;
    if (SetTimer(hwnd, kAudioPositionTimerId, kAudioPositionIntervalMs, nullptr)) {
        audio.timer_hwnd = hwnd;
        audio.position_timer_armed = true;
    }
}

/* ------------------------------------------------------ audio spectrum
 *
 * Real band magnitudes of the audio THIS APP is producing, captured
 * through WASAPI process-scoped loopback (ActivateAudioInterfaceAsync on
 * the VAD\Process_Loopback virtual device, include-target-process-tree,
 * Windows 10 2004+). Process scope is the honesty line: a system-wide
 * loopback would fold other applications' audio into the bands, and the
 * event contract promises the app's own playback only.
 *
 * The pipeline: a detached capture thread (MTA — the activation
 * completion must not depend on a pumping STA) drains the capture
 * client, downmixes to mono, and runs a hand-rolled 2048-point radix-2
 * FFT under a Hann window — in-box on purpose, no DSP dependency enters
 * the toolkit for a bar display. Bin magnitudes fold into 32 log-spaced
 * buckets covering 50 Hz..16 kHz (peak bin per bucket), convert to dBFS
 * against 1.0 full-scale float PCM, clamp to [-60, 0], and map linearly
 * to 0..255 — the shared scale every host emits. Every ~40 ms the
 * capture thread posts kAudioSpectrumMessage (the kAudioSessionMessage
 * marshalling, same reason: host state stays loop-thread-owned); the
 * window procedure snapshots the freshest bands and emits them through
 * the same callback path as every other audio report, so band delivery
 * follows the transport: started at play, retired at pause/stop/
 * teardown, skipped while a stream is buffering-stalled. Silence while
 * playing is a row of zeros, still emitted — the cadence follows the
 * transport, the magnitudes tell the truth.
 *
 * Everything here is additive: any failure (old OS, activation denied,
 * format rejected) means NO spectrum events ever, and playback runs
 * exactly as before — no crash, no retry storm. */

constexpr size_t kAudioSpectrumFftSize = 2048;
constexpr double kAudioSpectrumSampleRate = 48000.0;
constexpr double kAudioSpectrumBandLowHz = 50.0;
constexpr double kAudioSpectrumBandHighHz = 16000.0;
constexpr double kAudioSpectrumFloorDb = -60.0;

/* Signals the activation waiter below. Agile on purpose: the OS invokes
 * the completion on one of its own worker threads, and an agile handler
 * needs no apartment marshalling to get there. */
struct AudioSpectrumActivateWaiter final : public IActivateAudioInterfaceCompletionHandler, public IAgileObject {
    LONG refs = 1;
    HANDLE done = nullptr;

    AudioSpectrumActivateWaiter() { done = CreateEventW(nullptr, TRUE, FALSE, nullptr); }
    ~AudioSpectrumActivateWaiter() {
        if (done) CloseHandle(done);
    }
    AudioSpectrumActivateWaiter(const AudioSpectrumActivateWaiter &) = delete;
    AudioSpectrumActivateWaiter &operator=(const AudioSpectrumActivateWaiter &) = delete;

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void **out) override {
        if (!out) return E_POINTER;
        if (riid == IID_IUnknown || riid == kNativeSdkIID_IActivateAudioInterfaceCompletionHandler) {
            *out = static_cast<IActivateAudioInterfaceCompletionHandler *>(this);
            AddRef();
            return S_OK;
        }
        if (riid == IID_IAgileObject) {
            *out = static_cast<IAgileObject *>(this);
            AddRef();
            return S_OK;
        }
        *out = nullptr;
        return E_NOINTERFACE;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return (ULONG)InterlockedIncrement(&refs); }
    ULONG STDMETHODCALLTYPE Release() override {
        LONG value = InterlockedDecrement(&refs);
        if (value == 0) delete this;
        return (ULONG)value;
    }
    HRESULT STDMETHODCALLTYPE ActivateCompleted(IActivateAudioInterfaceAsyncOperation *) override {
        if (done) SetEvent(done);
        return S_OK;
    }
};

/* Activate an IAudioClient on the process-loopback virtual device for
 * THIS process tree. ActivateAudioInterfaceAsync is resolved from
 * mmdevapi.dll at runtime (module held for the process lifetime, like
 * Media Foundation): an OS without the export answers cleanly instead
 * of failing the toolkit's load. Called from an MTA thread — the
 * completion fires on an OS worker, so a bounded wait here never
 * deadlocks the way it would on the unpumped loop thread. */
static HRESULT audioSpectrumActivateClient(IAudioClient **out_client) {
    *out_client = nullptr;
    static HMODULE mmdevapi = LoadLibraryW(L"mmdevapi.dll");
    if (!mmdevapi) return E_NOTIMPL;
    typedef HRESULT(WINAPI * ActivateAudioInterfaceAsyncFn)(const WCHAR *, REFIID, PROPVARIANT *, IActivateAudioInterfaceCompletionHandler *, IActivateAudioInterfaceAsyncOperation **);
    static ActivateAudioInterfaceAsyncFn activate = reinterpret_cast<ActivateAudioInterfaceAsyncFn>(GetProcAddress(mmdevapi, "ActivateAudioInterfaceAsync"));
    if (!activate) return E_NOTIMPL;

    AUDIOCLIENT_ACTIVATION_PARAMS params = {};
    params.ActivationType = AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK;
    params.ProcessLoopbackParams.TargetProcessId = GetCurrentProcessId();
    params.ProcessLoopbackParams.ProcessLoopbackMode = PROCESS_LOOPBACK_MODE_INCLUDE_TARGET_PROCESS_TREE;
    PROPVARIANT prop = {};
    prop.vt = VT_BLOB;
    prop.blob.cbSize = sizeof(params);
    prop.blob.pBlobData = reinterpret_cast<BYTE *>(&params);

    AudioSpectrumActivateWaiter *waiter = new AudioSpectrumActivateWaiter();
    if (!waiter->done) {
        waiter->Release();
        return E_FAIL;
    }
    IActivateAudioInterfaceAsyncOperation *operation = nullptr;
    HRESULT hr = activate(VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK, kNativeSdkIID_IAudioClient, &prop, waiter, &operation);
    if (SUCCEEDED(hr) && operation) {
        /* Activation completes in milliseconds when it completes at all;
         * the deadline only guards against a wedged audio service. A
         * straggling completion after timeout lands on the waiter, whose
         * refcount keeps it alive until the OS lets go. */
        if (WaitForSingleObject(waiter->done, 5000) == WAIT_OBJECT_0) {
            HRESULT activated = E_FAIL;
            IUnknown *unknown = nullptr;
            if (SUCCEEDED(operation->GetActivateResult(&activated, &unknown)) && SUCCEEDED(activated) && unknown) {
                unknown->QueryInterface(kNativeSdkIID_IAudioClient, reinterpret_cast<void **>(out_client));
            }
            if (unknown) unknown->Release();
            hr = *out_client ? S_OK : (FAILED(activated) ? activated : E_NOINTERFACE);
        } else {
            hr = E_FAIL;
        }
    } else if (SUCCEEDED(hr)) {
        hr = E_FAIL;
    }
    if (operation) operation->Release();
    waiter->Release();
    return hr;
}

/* Process-loopback clients expose no GetMixFormat (there is no shared
 * mix on a virtual device), so the capture format is declared by us:
 * 32-bit float stereo at 48 kHz, the format the loopback engine
 * converts to on any modern box. Event-driven so the capture thread
 * sleeps between packets instead of polling. */
static HRESULT audioSpectrumInitializeClient(IAudioClient *client, HANDLE samples_ready) {
    WAVEFORMATEX format = {};
    format.wFormatTag = WAVE_FORMAT_IEEE_FLOAT;
    format.nChannels = 2;
    format.nSamplesPerSec = (DWORD)kAudioSpectrumSampleRate;
    format.wBitsPerSample = 32;
    format.nBlockAlign = (WORD)(format.nChannels * format.wBitsPerSample / 8);
    format.nAvgBytesPerSec = format.nSamplesPerSec * format.nBlockAlign;
    /* 200 ms buffer (in 100 ns units): generous slack for a worker
     * thread that also spends time in the FFT. */
    HRESULT hr = client->Initialize(AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_LOOPBACK | AUDCLNT_STREAMFLAGS_EVENTCALLBACK, 2000000, 0, &format, nullptr);
    if (FAILED(hr)) return hr;
    return client->SetEventHandle(samples_ready);
}

/* The honest support probe behind
 * native_sdk_windows_audio_spectrum_supported: attempt the real
 * activation-and-initialize path once on a short-lived MTA thread and
 * cache the verdict — never a version sniff, because policy (stripped
 * SKUs, a disabled audio service) can deny what the version promises.
 * The probe stream is released immediately; nothing keeps running. */
static bool audioSpectrumSupported() {
    static std::atomic<int> cached{-1};
    const int known = cached.load(std::memory_order_relaxed);
    if (known >= 0) return known != 0;
    bool ok = false;
    std::thread probe([&ok]() {
        (void)CoInitializeEx(nullptr, COINIT_MULTITHREADED | COINIT_DISABLE_OLE1DDE);
        IAudioClient *client = nullptr;
        if (SUCCEEDED(audioSpectrumActivateClient(&client)) && client) {
            HANDLE ready = CreateEventW(nullptr, FALSE, FALSE, nullptr);
            if (ready) {
                ok = SUCCEEDED(audioSpectrumInitializeClient(client, ready));
                CloseHandle(ready);
            }
            client->Release();
        }
        CoUninitialize();
    });
    probe.join();
    cached.store(ok ? 1 : 0, std::memory_order_relaxed);
    return ok;
}

/* In-place iterative radix-2 FFT (n a power of two): bit-reversal
 * permutation, then butterfly passes with a double-precision running
 * twiddle so rounding does not accumulate across the 1024-wide stages.
 * Textbook and ~30 lines — the whole reason no DSP library is needed. */
static void audioSpectrumFft(float *re, float *im, size_t n) {
    for (size_t i = 1, j = 0; i < n; ++i) {
        size_t bit = n >> 1;
        for (; j & bit; bit >>= 1) j ^= bit;
        j |= bit;
        if (i < j) {
            std::swap(re[i], re[j]);
            std::swap(im[i], im[j]);
        }
    }
    for (size_t len = 2; len <= n; len <<= 1) {
        const double angle = -2.0 * 3.14159265358979323846 / (double)len;
        const double step_re = cos(angle);
        const double step_im = sin(angle);
        for (size_t start = 0; start < n; start += len) {
            double w_re = 1.0;
            double w_im = 0.0;
            for (size_t k = 0; k < len / 2; ++k) {
                const size_t even = start + k;
                const size_t odd = start + k + len / 2;
                const double t_re = w_re * re[odd] - w_im * im[odd];
                const double t_im = w_re * im[odd] + w_im * re[odd];
                re[odd] = (float)(re[even] - t_re);
                im[odd] = (float)(im[even] - t_im);
                re[even] = (float)(re[even] + t_re);
                im[even] = (float)(im[even] + t_im);
                const double next_re = w_re * step_re - w_im * step_im;
                w_im = w_re * step_im + w_im * step_re;
                w_re = next_re;
            }
        }
    }
}

/* The 32 buckets as FFT-bin index ranges, computed once per capture:
 * log-spaced edges from 50 Hz to 16 kHz. A bucket narrower than one bin
 * (the lowest few, at 23.4 Hz/bin) folds the single bin nearest its
 * geometric center, so every bucket always reports a real magnitude. */
struct AudioSpectrumBandRange {
    size_t first = 0;
    size_t last = 0;
};

static void audioSpectrumComputeBandRanges(AudioSpectrumBandRange ranges[kAudioSpectrumBandCount]) {
    const double bin_hz = kAudioSpectrumSampleRate / (double)kAudioSpectrumFftSize;
    const double ratio = kAudioSpectrumBandHighHz / kAudioSpectrumBandLowHz;
    const size_t max_bin = kAudioSpectrumFftSize / 2 - 1;
    for (size_t band = 0; band < kAudioSpectrumBandCount; ++band) {
        const double lo = kAudioSpectrumBandLowHz * pow(ratio, (double)band / (double)kAudioSpectrumBandCount);
        const double hi = kAudioSpectrumBandLowHz * pow(ratio, (double)(band + 1) / (double)kAudioSpectrumBandCount);
        size_t first = (size_t)ceil(lo / bin_hz);
        size_t last = hi / bin_hz > 1.0 ? (size_t)ceil(hi / bin_hz) - 1 : 0;
        if (first < 1) first = 1;
        if (last > max_bin) last = max_bin;
        if (last < first) {
            size_t nearest = (size_t)lround(sqrt(lo * hi) / bin_hz);
            if (nearest < 1) nearest = 1;
            if (nearest > max_bin) nearest = max_bin;
            first = nearest;
            last = nearest;
        }
        ranges[band].first = first;
        ranges[band].last = last;
    }
}

/* One analysis pass: Hann window over the newest kAudioSpectrumFftSize
 * mono samples, FFT, then per bucket the PEAK bin magnitude converted
 * to dBFS (full scale = a 1.0-amplitude sine; the 4/N factor undoes the
 * FFT scaling and the Hann coherent gain of 0.5), clamped to [-60, 0]
 * and mapped linearly to 0..255. Silence lands at the floor: zeros. */
static void audioSpectrumAnalyze(const float *samples, const float *window, const AudioSpectrumBandRange *ranges, uint8_t out_bands[kAudioSpectrumBandCount]) {
    float re[kAudioSpectrumFftSize];
    float im[kAudioSpectrumFftSize];
    for (size_t i = 0; i < kAudioSpectrumFftSize; ++i) {
        re[i] = samples[i] * window[i];
        im[i] = 0.0f;
    }
    audioSpectrumFft(re, im, kAudioSpectrumFftSize);
    const double amplitude_scale = 4.0 / (double)kAudioSpectrumFftSize;
    for (size_t band = 0; band < kAudioSpectrumBandCount; ++band) {
        double peak = 0.0;
        for (size_t bin = ranges[band].first; bin <= ranges[band].last; ++bin) {
            const double magnitude = sqrt((double)re[bin] * re[bin] + (double)im[bin] * im[bin]);
            if (magnitude > peak) peak = magnitude;
        }
        const double amplitude = peak * amplitude_scale;
        double db = amplitude > 0.0 ? 20.0 * log10(amplitude) : kAudioSpectrumFloorDb;
        if (db < kAudioSpectrumFloorDb) db = kAudioSpectrumFloorDb;
        if (db > 0.0) db = 0.0;
        out_bands[band] = (uint8_t)lround((db - kAudioSpectrumFloorDb) / -kAudioSpectrumFloorDb * 255.0);
    }
}

/* The capture worker: bring the loopback stream up, then drain packets
 * into a mono ring, refresh the shared band snapshot roughly every half
 * FFT (~21 ms), and post one emission beat per ~40 ms until told to
 * stop. Failure at any bring-up step just returns — nothing ever posts,
 * so no spectrum events exist and playback never notices. */
static void audioSpectrumCaptureThread(std::shared_ptr<AudioSpectrumShared> shared) {
    (void)CoInitializeEx(nullptr, COINIT_MULTITHREADED | COINIT_DISABLE_OLE1DDE);
    IAudioClient *client = nullptr;
    IAudioCaptureClient *capture = nullptr;
    HANDLE ready = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    bool running = false;
    do {
        if (!ready) break;
        if (FAILED(audioSpectrumActivateClient(&client)) || !client) break;
        if (FAILED(audioSpectrumInitializeClient(client, ready))) break;
        if (FAILED(client->GetService(kNativeSdkIID_IAudioCaptureClient, reinterpret_cast<void **>(&capture))) || !capture) break;
        if (FAILED(client->Start())) break;
        running = true;
    } while (false);

    if (running) {
        float window[kAudioSpectrumFftSize];
        for (size_t i = 0; i < kAudioSpectrumFftSize; ++i) {
            window[i] = (float)(0.5 * (1.0 - cos(2.0 * 3.14159265358979323846 * (double)i / (double)(kAudioSpectrumFftSize - 1))));
        }
        AudioSpectrumBandRange ranges[kAudioSpectrumBandCount];
        audioSpectrumComputeBandRanges(ranges);
        float ring[kAudioSpectrumFftSize] = {};
        float ordered[kAudioSpectrumFftSize];
        size_t ring_pos = 0;
        size_t fresh_samples = 0;
        ULONGLONG last_packet_tick = GetTickCount64();
        ULONGLONG last_post_tick = 0;
        bool bands_zeroed = false;

        while (!shared->stop.load(std::memory_order_relaxed)) {
            WaitForSingleObject(ready, kAudioSpectrumIntervalMs);
            UINT32 frames = 0;
            while (SUCCEEDED(capture->GetNextPacketSize(&frames)) && frames > 0) {
                BYTE *data = nullptr;
                DWORD flags = 0;
                UINT32 got = 0;
                if (FAILED(capture->GetBuffer(&data, &got, &flags, nullptr, nullptr))) break;
                const float *stereo = reinterpret_cast<const float *>(data);
                const bool silent = (flags & AUDCLNT_BUFFERFLAGS_SILENT) != 0 || !data;
                for (UINT32 frame = 0; frame < got; ++frame) {
                    ring[ring_pos] = silent ? 0.0f : 0.5f * (stereo[frame * 2] + stereo[frame * 2 + 1]);
                    ring_pos = (ring_pos + 1) & (kAudioSpectrumFftSize - 1);
                }
                fresh_samples += got;
                capture->ReleaseBuffer(got);
                last_packet_tick = GetTickCount64();
            }
            if (fresh_samples >= kAudioSpectrumFftSize / 2) {
                fresh_samples = 0;
                bands_zeroed = false;
                const size_t tail = kAudioSpectrumFftSize - ring_pos;
                memcpy(ordered, ring + ring_pos, tail * sizeof(float));
                memcpy(ordered + tail, ring, ring_pos * sizeof(float));
                uint8_t bands[kAudioSpectrumBandCount];
                audioSpectrumAnalyze(ordered, window, ranges, bands);
                std::lock_guard<std::mutex> guard(shared->mutex);
                memcpy(shared->bands, bands, sizeof(bands));
            } else if (!bands_zeroed && GetTickCount64() - last_packet_tick > 250) {
                /* Loopback delivers packets only while the process
                 * renders; a starved stream must read as silence, not as
                 * the last magnitudes frozen mid-note. */
                bands_zeroed = true;
                memset(ring, 0, sizeof(ring));
                std::lock_guard<std::mutex> guard(shared->mutex);
                memset(shared->bands, 0, sizeof(shared->bands));
            }
            /* One emission beat per interval; the loop-thread handler
             * gates on the live transport (paused, stalled, replaced),
             * so a beat is never more than a queue hop plus a memcpy. */
            const ULONGLONG now = GetTickCount64();
            if (now - last_post_tick >= kAudioSpectrumIntervalMs) {
                last_post_tick = now;
                PostMessageW(shared->hwnd, kAudioSpectrumMessage, (WPARAM)shared->generation, 0);
            }
        }
        client->Stop();
    }

    if (capture) capture->Release();
    if (client) client->Release();
    if (ready) CloseHandle(ready);
    CoUninitialize();
}

/* Loop thread: hand the capture thread its stop flag and bump the
 * generation so in-flight emission posts land dead; download-cancel
 * style, nothing blocks. Idempotent, so every teardown path (pause,
 * stop, replacement, failure, destroy) can call it unconditionally. */
static void audioSpectrumStopCapture(Host *host) {
    AudioSpectrumState &spectrum = host->spectrum;
    spectrum.generation += 1;
    if (spectrum.shared) {
        spectrum.shared->stop.store(true, std::memory_order_relaxed);
        spectrum.shared.reset();
    }
}

/* Loop thread, on the play path: launch the capture worker. The cached
 * support probe gates entry, so an unsupported box pays one probe ever
 * and nothing per play. */
static void audioSpectrumStartCapture(Host *host) {
    AudioSpectrumState &spectrum = host->spectrum;
    if (spectrum.shared) return;
    if (!audioSpectrumSupported()) return;
    HWND hwnd = loopWindow(host);
    if (!hwnd) return;
    spectrum.generation += 1;
    spectrum.shared = std::make_shared<AudioSpectrumShared>();
    spectrum.shared->hwnd = hwnd;
    spectrum.shared->generation = spectrum.generation;
    std::thread(audioSpectrumCaptureThread, spectrum.shared).detach();
}

/* Whether any of the host's top-level windows still reaches the glass.
 * Keyed on the two occlusion facts this host trusts (the same decision
 * the occluded frame heartbeat makes): minimize (IsIconic) and the
 * close_policy .hide hide (policy_hidden — a menu-bar app's window off
 * the glass behind its tray icon must not keep 25 Hz spectrum
 * emissions flowing for a display nobody can see). The
 * covered-but-not-minimized case has no reliable cheap signal without
 * a DXGI presentation path, so covered windows keep full spectrum
 * cadence and only an app with every window minimized or policy-hidden
 * goes quiet. Checked across the whole window table because a spectrum
 * consumer may draw its bands in any of the app's windows. */
static bool audioAnyWindowReachesGlass(Host *host) {
    for (auto &entry : host->windows) {
        if (entry.second.hwnd && !IsIconic(entry.second.hwnd) && !entry.second.policy_hidden) return true;
    }
    return false;
}

/* One emission beat, marshalled from the capture thread; loop thread.
 * Stale generations (a stopped or replaced capture's stragglers) drop
 * here, and the live transport gates delivery: paused and stalled
 * transports emit nothing — the bars freeze honestly — while silence on
 * a rolling transport still emits its row of zeros. The occluded-
 * emission rule gates delivery too: SPECTRUM bands describe a display,
 * so while every window is minimized or policy-hidden no report is
 * emitted — no event wakes the runtime's update loop for glass nobody
 * can see, and the journal records the stretch as honest silence. The
 * capture thread keeps its ring fresh (it must drain the loopback
 * client regardless, and its FFT runs off the loop thread), so the
 * first beat after a restore or re-show delivers current bands —
 * honest within one report. */
static void audioHandleSpectrumMessage(Host *host, WPARAM generation) {
    AudioState &audio = host->audio;
    AudioSpectrumState &spectrum = host->spectrum;
    if (!spectrum.shared || (uint64_t)generation != spectrum.generation) return;
    if (!audio.active || !audio.playing || audio.buffering) return;
    if (!audioAnyWindowReachesGlass(host)) return;
    uint8_t bands[kAudioSpectrumBandCount];
    {
        std::lock_guard<std::mutex> guard(spectrum.shared->mutex);
        memcpy(bands, spectrum.shared->bands, sizeof(bands));
    }
    audioEmitSpectrum(host, bands);
}

/* ------------------------------------------------------- audio capture
 * Default microphone capture uses the default eCapture endpoint; system
 * capture uses the default eRender endpoint with WASAPI's loopback flag.
 * Shared-mode conversion asks the in-box audio engine for the SDK's exact
 * signed-16 format, so device-native rates/layouts never leak across the
 * platform seam. Each source owns a joinable worker: stop is the required
 * quiescence fence before the Zig sink storage can be cleared. */
static void audioCaptureThread(std::shared_ptr<AudioCaptureShared> shared) {
    HRESULT com_hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED | COINIT_DISABLE_OLE1DDE);
    IMMDeviceEnumerator *enumerator = nullptr;
    IMMDevice *device = nullptr;
    IAudioClient *client = nullptr;
    IAudioCaptureClient *capture = nullptr;
    HANDLE ready = nullptr;
    bool running = false;
    do {
        if (FAILED(CoCreateInstance(kNativeSdkCLSID_MMDeviceEnumerator, nullptr, CLSCTX_ALL,
                kNativeSdkIID_IMMDeviceEnumerator, reinterpret_cast<void **>(&enumerator))) || !enumerator) break;
        const EDataFlow flow = shared->source == 1 ? eRender : eCapture;
        if (FAILED(enumerator->GetDefaultAudioEndpoint(flow, eConsole, &device)) || !device) break;
        if (FAILED(device->Activate(kNativeSdkIID_IAudioClient, CLSCTX_ALL, nullptr,
                reinterpret_cast<void **>(&client))) || !client) break;
        WAVEFORMATEX format = {};
        format.wFormatTag = WAVE_FORMAT_PCM;
        format.nChannels = shared->channels;
        format.nSamplesPerSec = shared->sample_rate;
        format.wBitsPerSample = 16;
        format.nBlockAlign = (WORD)(format.nChannels * 2);
        format.nAvgBytesPerSec = format.nSamplesPerSec * format.nBlockAlign;
        DWORD flags = AUDCLNT_STREAMFLAGS_EVENTCALLBACK |
            AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM |
            AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
        if (shared->source == 1) flags |= AUDCLNT_STREAMFLAGS_LOOPBACK;
        if (FAILED(client->Initialize(AUDCLNT_SHAREMODE_SHARED, flags, 1000000, 0, &format, nullptr))) break;
        ready = CreateEventW(nullptr, FALSE, FALSE, nullptr);
        if (!ready || FAILED(client->SetEventHandle(ready))) break;
        if (FAILED(client->GetService(kNativeSdkIID_IAudioCaptureClient, reinterpret_cast<void **>(&capture))) || !capture) break;
        if (FAILED(client->Start())) break;
        running = true;
    } while (false);

    if (!running) {
        if (!shared->stop.load(std::memory_order_relaxed) && shared->push) {
            shared->push(shared->context, 2, shared->source, shared->sample_rate,
                shared->channels, 0, 0, nullptr, 0);
        }
    } else {
        if (shared->push && shared->push(shared->context, 0, shared->source,
                shared->sample_rate, shared->channels, 0, 0, nullptr, 0) == 1) {
            shared->stop.store(true, std::memory_order_relaxed);
        }
        const UINT32 max_frames = 3840u / ((UINT32)shared->channels * 2u);
        int16_t silence[1920] = {};
        bool terminal_error = false;
        while (!shared->stop.load(std::memory_order_relaxed)) {
            const DWORD wait_result = WaitForSingleObject(ready, 50);
            /* A timeout is also a polling fallback for loopback endpoints
             * whose event notification is late or absent. */
            if (wait_result != WAIT_OBJECT_0 && wait_result != WAIT_TIMEOUT) {
                terminal_error = true;
                break;
            }
            while (!shared->stop.load(std::memory_order_relaxed)) {
                UINT32 pending = 0;
                if (FAILED(capture->GetNextPacketSize(&pending))) {
                    terminal_error = true;
                    break;
                }
                if (pending == 0) break;
                BYTE *data = nullptr;
                UINT32 frames = 0;
                DWORD packet_flags = 0;
                if (FAILED(capture->GetBuffer(&data, &frames, &packet_flags, nullptr, nullptr))) {
                    terminal_error = true;
                    break;
                }
                UINT32 offset = 0;
                while (offset < frames && !shared->stop.load(std::memory_order_relaxed)) {
                    const UINT32 chunk = std::min(max_frames, frames - offset);
                    const size_t byte_len = (size_t)chunk * shared->channels * 2;
                    const uint8_t *pcm = ((packet_flags & AUDCLNT_BUFFERFLAGS_SILENT) || !data)
                        ? reinterpret_cast<const uint8_t *>(silence)
                        : data + (size_t)offset * shared->channels * 2;
                    const int result = shared->push ? shared->push(shared->context, 1,
                        shared->source, shared->sample_rate, shared->channels,
                        gpuTimestampNs(), chunk, pcm, byte_len) : 1;
                    if (result == 1) shared->stop.store(true, std::memory_order_relaxed);
                    offset += chunk;
                }
                if (FAILED(capture->ReleaseBuffer(frames))) {
                    terminal_error = true;
                    break;
                }
            }
            if (terminal_error) break;
        }
        if (terminal_error && !shared->stop.load(std::memory_order_relaxed) && shared->push) {
            shared->push(shared->context, 2, shared->source, shared->sample_rate,
                shared->channels, 0, 0, nullptr, 0);
        }
        client->Stop();
    }
    if (capture) capture->Release();
    if (client) client->Release();
    if (device) device->Release();
    if (enumerator) enumerator->Release();
    if (ready) CloseHandle(ready);
    if (SUCCEEDED(com_hr)) CoUninitialize();
}

static void audioCaptureStop(Host *host, int source) {
    if (!host || source < 0 || source > 1) return;
    AudioCaptureState &state = host->captures[source];
    if (state.shared) state.shared->stop.store(true, std::memory_order_relaxed);
    if (state.worker.joinable()) state.worker.join();
    state.shared.reset();
}

static void audioCaptureStopAll(Host *host) {
    audioCaptureStop(host, 0);
    audioCaptureStop(host, 1);
}

/* Release the whole pipeline. The session retires through Close(): the
 * event pump answers the MESessionClosed handshake by shutting source
 * and session down on the worker thread, so the loop never blocks. The
 * download is cancelled when the caller says so (replacement, explicit
 * stop, failure — a skipped track should not keep burning bandwidth)
 * but ORPHANED on natural completion: it is usually already done, and
 * letting a straggler finish installs the cache entry the completed
 * play earned. */
static void audioReleaseSession(Host *host, bool cancel_download) {
    AudioState &audio = host->audio;
    audioStopPositionTimer(host);
    audioSpectrumStopCapture(host);
    audio.generation += 1;
    if (audio.clock) {
        audio.clock->Release();
        audio.clock = nullptr;
    }
    const bool had_session = audio.session != nullptr;
    if (audio.session) {
        if (FAILED(audio.session->Close())) {
            /* Close refused (session already dead): shut down inline;
             * the pump's next callback fails and retires itself. */
            if (audio.source) audio.source->Shutdown();
            audio.session->Shutdown();
        }
        audio.session->Release();
        audio.session = nullptr;
    }
    if (audio.source) {
        /* No session pump owns a pending (resolved-but-unattached)
         * source, so it is shut down here. */
        if (!had_session) audio.source->Shutdown();
        audio.source->Release();
        audio.source = nullptr;
    }
    if (audio.resolve_mailbox) {
        /* Close the load's mailbox: a resolution still in flight now
         * shuts its source down itself, and one that already arrived but
         * was never collected is released here. */
        IMFMediaSource *uncollected = nullptr;
        {
            std::lock_guard<std::mutex> guard(audio.resolve_mailbox->mutex);
            audio.resolve_mailbox->open = false;
            uncollected = audio.resolve_mailbox->source;
            audio.resolve_mailbox->source = nullptr;
        }
        if (uncollected) {
            uncollected->Shutdown();
            uncollected->Release();
        }
    }
    if (cancel_download && audio.download_cancel) audio.download_cancel->cancelled.store(true);
    const uint64_t generation = audio.generation;
    audio = AudioState{};
    audio.generation = generation;
}

/* Build the playback topology (every selected audio stream into a
 * Streaming Audio Renderer; other streams deselected) on the pending
 * source and arm the event pump. Duration comes off the presentation
 * descriptor now; LOADED waits for the topology-ready note. */
static bool audioAttachSession(Host *host) {
    AudioState &audio = host->audio;
    IMFMediaSource *source = audio.source;
    if (!source) return false;
    HWND hwnd = loopWindow(host);
    if (!hwnd) return false;
    IMFMediaSession *session = nullptr;
    if (FAILED(MFCreateMediaSession(nullptr, &session)) || !session) return false;
    IMFPresentationDescriptor *descriptor = nullptr;
    IMFTopology *topology = nullptr;
    bool ok = false;
    do {
        if (FAILED(source->CreatePresentationDescriptor(&descriptor)) || !descriptor) break;
        UINT64 duration_hns = 0;
        if (SUCCEEDED(descriptor->GetUINT64(MF_PD_DURATION, &duration_hns))) audio.duration_ms = duration_hns / 10000ull;
        if (FAILED(MFCreateTopology(&topology)) || !topology) break;
        DWORD stream_count = 0;
        if (FAILED(descriptor->GetStreamDescriptorCount(&stream_count))) break;
        DWORD audio_streams = 0;
        for (DWORD index = 0; index < stream_count; ++index) {
            BOOL selected = FALSE;
            IMFStreamDescriptor *stream = nullptr;
            if (FAILED(descriptor->GetStreamDescriptorByIndex(index, &selected, &stream)) || !stream) continue;
            GUID major = {};
            IMFMediaTypeHandler *handler = nullptr;
            if (SUCCEEDED(stream->GetMediaTypeHandler(&handler)) && handler) {
                handler->GetMajorType(&major);
                handler->Release();
            }
            if (!selected || major != MFMediaType_Audio) {
                if (selected) descriptor->DeselectStream(index);
                stream->Release();
                continue;
            }
            IMFTopologyNode *source_node = nullptr;
            IMFTopologyNode *output_node = nullptr;
            IMFActivate *renderer = nullptr;
            const bool added = SUCCEEDED(MFCreateTopologyNode(MF_TOPOLOGY_SOURCESTREAM_NODE, &source_node)) &&
                SUCCEEDED(source_node->SetUnknown(MF_TOPONODE_SOURCE, source)) &&
                SUCCEEDED(source_node->SetUnknown(MF_TOPONODE_PRESENTATION_DESCRIPTOR, descriptor)) &&
                SUCCEEDED(source_node->SetUnknown(MF_TOPONODE_STREAM_DESCRIPTOR, stream)) &&
                SUCCEEDED(MFCreateTopologyNode(MF_TOPOLOGY_OUTPUT_NODE, &output_node)) &&
                SUCCEEDED(MFCreateAudioRendererActivate(&renderer)) &&
                SUCCEEDED(output_node->SetObject(renderer)) &&
                SUCCEEDED(topology->AddNode(source_node)) &&
                SUCCEEDED(topology->AddNode(output_node)) &&
                SUCCEEDED(source_node->ConnectOutput(0, output_node, 0));
            if (renderer) renderer->Release();
            if (output_node) output_node->Release();
            if (source_node) source_node->Release();
            stream->Release();
            if (added) audio_streams += 1;
        }
        if (audio_streams == 0) break;
        if (FAILED(session->SetTopology(0, topology))) break;
        ok = true;
    } while (false);
    if (topology) topology->Release();
    if (descriptor) descriptor->Release();
    if (!ok) {
        session->Shutdown();
        session->Release();
        return false;
    }
    audio.session = session;
    /* The pump owns its refs (constructor AddRefs) and self-releases at
     * MESessionClosed or on pump failure. */
    AudioSessionEventForwarder *pump = new AudioSessionEventForwarder(session, source, hwnd, audio.generation);
    if (FAILED(session->BeginGetEvent(pump, nullptr))) {
        pump->Release();
        source->Shutdown();
        session->Shutdown();
        session->Release();
        audio.session = nullptr;
        return false;
    }
    return true;
}

/* Start (optionally at a position); a paused transport pauses again
 * immediately — the session applies the queued pair in order, landing
 * paused at the new position (the Media Foundation scrub idiom). */
static void audioStartTransport(Host *host, bool has_position, uint64_t position_ms) {
    AudioState &audio = host->audio;
    if (!audio.session) return;
    PROPVARIANT start = {};
    if (has_position) {
        start.vt = VT_I8;
        start.hVal.QuadPart = (LONGLONG)position_ms * 10000;
    } else {
        start.vt = VT_EMPTY;
    }
    audio.session->Start(&kNativeSdkAudioTimeFormat, &start);
    if (!audio.playing) audio.session->Pause();
}

/* Per-stream volume on the Streaming Audio Renderer — pipeline-local,
 * unlike the policy (per-app mixer) volume service, so the app's mixer
 * entry is never mutated. */
static void audioApplyVolume(Host *host) {
    AudioState &audio = host->audio;
    if (!audio.session) return;
    IMFAudioStreamVolume *volume = nullptr;
    if (FAILED(MFGetService(audio.session, MR_STREAM_VOLUME_SERVICE, kNativeSdkIID_IMFAudioStreamVolume, reinterpret_cast<void **>(&volume))) || !volume) return;
    UINT32 channels = 0;
    if (SUCCEEDED(volume->GetChannelCount(&channels)) && channels > 0 && channels <= 16) {
        float levels[16];
        for (UINT32 index = 0; index < channels; ++index) levels[index] = audio.volume;
        volume->SetAllVolumes(channels, levels);
    }
    volume->Release();
}

/* Synchronous local-file load: 0 loaded (the asynchronous LOADED
 * acknowledgment follows at topology ready), 1 missing file, 2
 * undecodable — the macOS host's result contract. */
static int audioLoadPathInternal(Host *host, const std::string &path) {
    audioReleaseSession(host, true);
    std::wstring wide = widen(path);
    if (!regularFileExists(wide)) return 1;
    if (!audioEnsureMediaFoundation()) return 2;
    IMFSourceResolver *resolver = nullptr;
    if (FAILED(MFCreateSourceResolver(&resolver)) || !resolver) return 2;
    MF_OBJECT_TYPE type = MF_OBJECT_INVALID;
    IUnknown *object = nullptr;
    /* A cache entry's name is a hash, so resolution must sniff content
     * instead of trusting the extension. */
    const HRESULT hr = resolver->CreateObjectFromURL(wide.c_str(), MF_RESOLUTION_MEDIASOURCE | MF_RESOLUTION_CONTENT_DOES_NOT_HAVE_TO_MATCH_EXTENSION_OR_MIME_TYPE, nullptr, &type, &object);
    resolver->Release();
    if (FAILED(hr) || !object) return 2;
    IMFMediaSource *source = nullptr;
    object->QueryInterface(kNativeSdkIID_IMFMediaSource, reinterpret_cast<void **>(&source));
    object->Release();
    if (!source) return 2;
    AudioState &audio = host->audio;
    audio.active = true;
    audio.source = source;
    if (!audioAttachSession(host)) {
        audioReleaseSession(host, false);
        return 2;
    }
    return 0;
}

/* URL sources: verified cache entry first (plays as a plain local file,
 * no network), then an asynchronously resolved progressive stream with
 * a parallel cache-filling download. Returns 1 for the cache hit, 0 for
 * a started stream, 2 when the URL cannot be used; everything
 * asynchronous — readiness, stalls, natural end, network death —
 * arrives as audio reports. */
static int audioLoadUrlInternal(Host *host, const std::string &url, const std::string &cache_path, uint64_t expected_bytes) {
    audioReleaseSession(host, true);
    if (url.find("://") == std::string::npos) return 2;
    if (!cache_path.empty()) {
        std::wstring cache_wide = widen(cache_path);
        bool exists = false;
        const uint64_t size = audioFileSize(cache_wide, &exists);
        if (exists) {
            if (expected_bytes == 0 || size == expected_bytes) {
                if (audioLoadPathInternal(host, cache_path) == 0) return 1;
                /* An entry with the right size that will not decode is
                 * corrupt — fall through to discard and re-stream. */
            }
            /* Partial, stale, or corrupt: a bad cache entry never
             * plays, and never survives to fool the next lookup. */
            DeleteFileW(cache_wide.c_str());
        }
    }
    if (!audioEnsureMediaFoundation()) return 2;
    HWND hwnd = loopWindow(host);
    if (!hwnd) return 2;
    IMFSourceResolver *resolver = nullptr;
    if (FAILED(MFCreateSourceResolver(&resolver)) || !resolver) return 2;
    AudioState &audio = host->audio;
    audio.active = true;
    audio.url_source = true;
    /* A fresh stream has no bytes yet: buffering starts true and drops
     * when the session actually starts rolling. */
    audio.buffering = true;
    audio.resolve_mailbox = std::make_shared<AudioSourceMailbox>();
    AudioSourceResolveForwarder *forwarder = new AudioSourceResolveForwarder(resolver, audio.resolve_mailbox, hwnd, audio.generation);
    const HRESULT hr = resolver->BeginCreateObjectFromURL(widen(url).c_str(), MF_RESOLUTION_MEDIASOURCE, nullptr, nullptr, forwarder, nullptr);
    forwarder->Release();
    resolver->Release();
    if (FAILED(hr)) {
        audioReleaseSession(host, false);
        return 2;
    }
    if (!cache_path.empty()) {
        audio.download_cancel = std::make_shared<AudioDownloadCancel>();
        std::thread(audioCacheDownloadThread, url, widen(cache_path), expected_bytes, audio.download_cancel).detach();
    }
    return 0;
}

/* Topology resolved: apply the queued transport intent (volume, seek,
 * play), THEN acknowledge with LOADED so the event carries the honest
 * playing flag — the runtime issues play immediately after load, before
 * readiness, exactly like the macOS local path. */
static void audioTopologyReady(Host *host) {
    AudioState &audio = host->audio;
    audio.ready = true;
    if (audio.volume != 1.0f) audioApplyVolume(host);
    if (audio.has_pending_seek || audio.pending_play) {
        audioStartTransport(host, audio.has_pending_seek, audio.pending_seek_ms);
    }
    audio.pending_play = false;
    audio.has_pending_seek = false;
    if (!audio.loaded_emitted) {
        audio.loaded_emitted = true;
        audioEmitEvent(host, kAudioEventLoaded);
    }
}

/* Natural end of the track. Retire-before-emit discipline (mirroring
 * the macOS host): the completion Msg routinely starts the NEXT track
 * from inside its own dispatch, and tearing down afterwards would
 * destroy the player that load just installed. The duration is captured
 * first so the event carries the honest terminal position. The cache
 * download is orphaned, not cancelled — completion is what earned the
 * cache entry. */
static void audioCompleted(Host *host) {
    const uint64_t duration_ms = host->audio.duration_ms;
    audioReleaseSession(host, false);
    audioEmitReport(host, kAudioEventCompleted, duration_ms, duration_ms, 0, 0);
}

/* A load that never became playable or a pipeline that died mid-flight:
 * one FAILED report, player retired first. The cache download dies too
 * — bytes from a failing source are not trustworthy. */
static void audioFailed(Host *host) {
    audioReleaseSession(host, true);
    audioEmitReport(host, kAudioEventFailed, 0, 0, 0, 0);
}

/* Loop thread, on kAudioNoteSourceResolved: take the resolved source
 * out of the current load's mailbox. */
static bool audioCollectResolvedSource(Host *host) {
    AudioState &audio = host->audio;
    if (!audio.resolve_mailbox) return false;
    std::lock_guard<std::mutex> guard(audio.resolve_mailbox->mutex);
    audio.source = audio.resolve_mailbox->source;
    audio.resolve_mailbox->source = nullptr;
    return audio.source != nullptr;
}

/* Distilled session notes, marshalled from Media Foundation worker
 * threads via PostMessage; loop thread. Stale generations (a replaced
 * or stopped playback's stragglers) are dropped here. */
static void audioHandleSessionMessage(Host *host, WPARAM note, LPARAM generation) {
    AudioState &audio = host->audio;
    if (!audio.active || (uint64_t)generation != audio.generation) return;
    switch (note) {
        case kAudioNoteSourceResolved:
            if (!audioCollectResolvedSource(host) || !audioAttachSession(host)) audioFailed(host);
            break;
        case kAudioNoteSourceFailed:
        case kAudioNoteError:
            audioFailed(host);
            break;
        case kAudioNoteTopologyReady:
            audioTopologyReady(host);
            break;
        case kAudioNoteStarted:
            /* The transport is rolling: a fresh stream's optimistic
             * buffering flag drops here and is emitted immediately (not
             * at the next tick), like the macOS timeControl transition. */
            if (audio.buffering) {
                audio.buffering = false;
                audioEmitEvent(host, kAudioEventPosition);
            }
            break;
        case kAudioNoteBufferingStarted:
            if (!audio.buffering) {
                audio.buffering = true;
                audioEmitEvent(host, kAudioEventPosition);
            }
            break;
        case kAudioNoteBufferingStopped:
            if (audio.buffering) {
                audio.buffering = false;
                audioEmitEvent(host, kAudioEventPosition);
            }
            break;
        case kAudioNoteEnded:
            audioCompleted(host);
            break;
        default:
            break;
    }
}

/* WM_TIMER for the audio position tick: emit one position report while
 * a playback is live; a straggler after teardown retires itself. */
static bool handleAudioTimerMessage(Host *host, WPARAM wparam) {
    if (wparam != kAudioPositionTimerId) return false;
    if (!host->audio.active) {
        audioStopPositionTimer(host);
        return true;
    }
    audioEmitEvent(host, kAudioEventPosition);
    return true;
}

static void destroyChildWebViewsForWindow(Host *host, uint64_t window_id) {
    if (!host) return;
    for (auto it = host->webviews.begin(); it != host->webviews.end();) {
        if (it->second.window_id == window_id) {
            endViewDownloads(host, window_id, it->second.label, kWebViewDownloadCancelled);
#if NATIVE_SDK_HAS_WEBVIEW2
            cancelViewResources(host, it->second);
            if (it->second.controller) it->second.controller->Close();
#endif
            if (it->second.hwnd) DestroyWindow(it->second.hwnd);
            it = host->webviews.erase(it);
        } else {
            ++it;
        }
    }
}

static void destroyAllWindows(Host *host) {
    if (!host) return;
    for (auto &entry : host->windows) {
        destroyNativeViewsForWindow(host, entry.first);
        destroyChildWebViewsForWindow(host, entry.first);
        if (entry.second.hwnd) {
            DestroyWindow(entry.second.hwnd);
            entry.second.hwnd = nullptr;
            entry.second.top_resize_strip = nullptr;
        }
    }
}

#if NATIVE_SDK_HAS_WEBVIEW2
using CreateEnvironmentFn = HRESULT (STDAPICALLTYPE *)(PCWSTR, PCWSTR, ICoreWebView2EnvironmentOptions *, ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler *);

/* The event-handler factory. The full WRL provides this as
 * Microsoft::WRL::Callback, but the mingw WRL subset only carries ComPtr,
 * so the handful of WebView2 completion and event handlers are built on
 * this minimal equivalent: one refcounted COM object per handler that
 * forwards Invoke to the wrapped callable. QueryInterface needs each
 * handler's IID at runtime; the constants mirror the interface
 * declarations in WebView2.h (mingw's __uuidof only covers interfaces
 * its own headers declare, the same reason the WIC GUIDs further down
 * are defined locally). */
static const GUID kNativeSdkIID_EnvironmentCompletedHandler = {0x4e8a3389, 0xc9d8, 0x4bd2, {0xb6, 0xb5, 0x12, 0x4f, 0xee, 0x6c, 0xc1, 0x4d}};
static const GUID kNativeSdkIID_ControllerCompletedHandler = {0x6c4819f3, 0xc9b7, 0x4260, {0x81, 0x27, 0xc9, 0xf5, 0xbd, 0xe7, 0xf6, 0x8c}};
static const GUID kNativeSdkIID_WebMessageReceivedHandler = {0x57213f19, 0x00e6, 0x49fa, {0x8e, 0x07, 0x89, 0x8e, 0xa0, 0x1e, 0xcb, 0xd2}};
static const GUID kNativeSdkIID_AcceleratorKeyPressedHandler = {0xb29c7e28, 0xfa79, 0x41a8, {0x8e, 0x44, 0x65, 0x81, 0x1c, 0x76, 0xdc, 0xb2}};
static const GUID kNativeSdkIID_FocusChangedHandler = {0x05ea24bd, 0x6452, 0x4926, {0x90, 0x14, 0x4b, 0x82, 0xb4, 0x98, 0x13, 0x5d}};
static const GUID kNativeSdkIID_WebResourceRequestedHandler = {0xab00b74c, 0x15f1, 0x4646, {0x80, 0xe8, 0xe7, 0x63, 0x41, 0xd2, 0x5d, 0x71}};
static const GUID kNativeSdkIID_NavigationStartingHandler = {0x9adbe429, 0xf36d, 0x432b, {0x9d, 0xdc, 0xf8, 0x88, 0x1f, 0xbd, 0x76, 0xe3}};

template <typename Interface> struct WebView2HandlerIid;
template <> struct WebView2HandlerIid<ICoreWebView2AddScriptToExecuteOnDocumentCreatedCompletedHandler> {
    static const GUID &value() { return IID_ICoreWebView2AddScriptToExecuteOnDocumentCreatedCompletedHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler> {
    static const GUID &value() { return kNativeSdkIID_EnvironmentCompletedHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler> {
    static const GUID &value() { return kNativeSdkIID_ControllerCompletedHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2WebMessageReceivedEventHandler> {
    static const GUID &value() { return kNativeSdkIID_WebMessageReceivedHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2AcceleratorKeyPressedEventHandler> {
    static const GUID &value() { return kNativeSdkIID_AcceleratorKeyPressedHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2FocusChangedEventHandler> {
    static const GUID &value() { return kNativeSdkIID_FocusChangedHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2WebResourceRequestedEventHandler> {
    static const GUID &value() { return kNativeSdkIID_WebResourceRequestedHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2NavigationStartingEventHandler> {
    static const GUID &value() { return kNativeSdkIID_NavigationStartingHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2DocumentTitleChangedEventHandler> {
    static const GUID &value() { return IID_ICoreWebView2DocumentTitleChangedEventHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler> {
    static const GUID &value() { return IID_ICoreWebView2CallDevToolsProtocolMethodCompletedHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2DevToolsProtocolEventReceivedEventHandler> {
    static const GUID &value() { return IID_ICoreWebView2DevToolsProtocolEventReceivedEventHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2ContentLoadingEventHandler> {
    static const GUID &value() { return IID_ICoreWebView2ContentLoadingEventHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2NavigationCompletedEventHandler> {
    static const GUID &value() { return IID_ICoreWebView2NavigationCompletedEventHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2HistoryChangedEventHandler> {
    static const GUID &value() { return IID_ICoreWebView2HistoryChangedEventHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2SourceChangedEventHandler> {
    static const GUID &value() { return IID_ICoreWebView2SourceChangedEventHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2NewWindowRequestedEventHandler> {
    static const GUID &value() { return IID_ICoreWebView2NewWindowRequestedEventHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2ProcessFailedEventHandler> {
    static const GUID &value() { return IID_ICoreWebView2ProcessFailedEventHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2BrowserProcessExitedEventHandler> {
    static const GUID &value() { return IID_ICoreWebView2BrowserProcessExitedEventHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2ContextMenuRequestedEventHandler> {
    static const GUID &value() { return IID_ICoreWebView2ContextMenuRequestedEventHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2PermissionRequestedEventHandler> {
    static const GUID &value() { return IID_ICoreWebView2PermissionRequestedEventHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2DownloadStartingEventHandler> {
    static const GUID &value() { return IID_ICoreWebView2DownloadStartingEventHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2StateChangedEventHandler> {
    static const GUID &value() { return IID_ICoreWebView2StateChangedEventHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2GetNonDefaultPermissionSettingsCompletedHandler> {
    static const GUID &value() { return IID_ICoreWebView2GetNonDefaultPermissionSettingsCompletedHandler; }
};

/* Every handler interface above declares a two-argument Invoke; this
 * trait reads the argument types off the interface so the override below
 * matches exactly. */
template <typename Method> struct WebView2InvokeSignature;
template <typename Interface, typename FirstArg, typename SecondArg>
struct WebView2InvokeSignature<HRESULT (STDMETHODCALLTYPE Interface::*)(FirstArg, SecondArg)> {
    using First = FirstArg;
    using Second = SecondArg;
};

template <typename Interface, typename Callable>
class WebView2Handler final : public Interface {
public:
    explicit WebView2Handler(Callable callable) : callable_(std::move(callable)) {}
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void **object) override {
        if (!object) return E_POINTER;
        if (IsEqualIID(riid, WebView2HandlerIid<Interface>::value()) || IsEqualIID(riid, IID_IUnknown)) {
            *object = static_cast<Interface *>(this);
            AddRef();
            return S_OK;
        }
        *object = nullptr;
        return E_NOINTERFACE;
    }
    ULONG STDMETHODCALLTYPE AddRef() override {
        return refs_.fetch_add(1, std::memory_order_relaxed) + 1;
    }
    ULONG STDMETHODCALLTYPE Release() override {
        ULONG remaining = refs_.fetch_sub(1, std::memory_order_acq_rel) - 1;
        if (remaining == 0) delete this;
        return remaining;
    }
    HRESULT STDMETHODCALLTYPE Invoke(
        typename WebView2InvokeSignature<decltype(&Interface::Invoke)>::First first,
        typename WebView2InvokeSignature<decltype(&Interface::Invoke)>::Second second) override {
        return callable_(first, second);
    }

private:
    std::atomic<ULONG> refs_{1};
    Callable callable_;
};

template <typename Interface, typename Callable>
static ComPtr<Interface> Callback(Callable callable) {
    ComPtr<Interface> handler;
    handler.Attach(new WebView2Handler<Interface, Callable>(std::move(callable)));
    return handler;
}

/* WebView2 starts as a browser: DevTools, browser shortcuts (F5, Ctrl+R,
 * Ctrl+P, Ctrl+F, F12, Alt+Left, ...), the browser context menu, page zoom
 * by Ctrl+wheel, Ctrl+Plus and pinch, swipe navigation and the link status
 * bar are all on. An app's WebView gets the app's settings before its
 * first navigation, as wry sets them for Tauri: DevTools follow the
 * build, the status bar is off, the browser keys and the context menu
 * stay unless the manifest turns them off, and zoom and swipe navigation
 * stay off unless it turns them on. With the browser keys off, editing
 * keys (copy, paste, undo, select all) still work, and
 * AcceleratorKeyPressed still reports every key, so app shortcuts keep
 * working. A runtime too old for one of the later settings interfaces
 * keeps that one default. */
static void applyAppWebViewSettings(const Host *host, ICoreWebView2 *webview) {
    ComPtr<ICoreWebView2Settings> settings;
    if (FAILED(webview->get_Settings(&settings)) || !settings) return;
    settings->put_AreDevToolsEnabled(host->webview_inspection ? TRUE : FALSE);
    settings->put_AreDefaultContextMenusEnabled(host->webview_context_menu == kWebViewContextMenuNone ? FALSE : TRUE);
    settings->put_IsZoomControlEnabled(host->webview_zoom ? TRUE : FALSE);
    settings->put_IsStatusBarEnabled(FALSE);
    ComPtr<ICoreWebView2Settings3> shortcuts;
    if (SUCCEEDED(settings->QueryInterface(IID_ICoreWebView2Settings3, reinterpret_cast<void **>(shortcuts.GetAddressOf()))) && shortcuts)
        shortcuts->put_AreBrowserAcceleratorKeysEnabled(host->webview_browser_shortcuts ? TRUE : FALSE);
    ComPtr<ICoreWebView2Settings5> pinch;
    if (SUCCEEDED(settings->QueryInterface(IID_ICoreWebView2Settings5, reinterpret_cast<void **>(pinch.GetAddressOf()))) && pinch)
        pinch->put_IsPinchZoomEnabled(host->webview_zoom ? TRUE : FALSE);
    ComPtr<ICoreWebView2Settings6> swipe;
    if (SUCCEEDED(settings->QueryInterface(IID_ICoreWebView2Settings6, reinterpret_cast<void **>(swipe.GetAddressOf()))) && swipe)
        swipe->put_IsSwipeNavigationEnabled(host->webview_swipe_navigation ? TRUE : FALSE);
}

static const native_sdk_webview_policy_t *webViewPolicy(const Host *host, const std::string &label) {
    return native_sdk_webview_policy(host->webview_policies, label.c_str());
}

static bool childAllowsUrl(const native_sdk_webview_policy_t *policy, const std::string &uri, const ChildWebView *view = nullptr) {
    const std::string origin = originForUrl(uri);
    // WebView2 presents bundled pages under a synthetic HTTPS origin.
    if (origin == kAssetVirtualOrigin) {
        const std::string logical_origin = view ? assetOrigin(*view) : "zero://app";
        const std::string logical = logical_origin + uri.substr(origin.size());
        return native_sdk_webview_allows(policy, logical.c_str(), logical_origin.c_str());
    }
    return native_sdk_webview_allows(policy, uri.c_str(), origin.c_str());
}

static bool webViewAllowsNavigation(const Host *host, const ChildWebView &view, const std::string &uri) {
    if (const auto *policy = webViewPolicy(host, view.label)) return childAllowsUrl(policy, uri, &view);
    return isInternalAssetUrl(view, uri) || uri.empty() || uri.rfind("about:", 0) == 0 || policyListMatches(host->allowed_origins, uri);
}

/* The manifest's answer for one WebView2 permission kind, or ask for the
 * kinds it does not cover, which keeps WebView2's default for them. */
static int permissionForKind(const int *permissions, COREWEBVIEW2_PERMISSION_KIND kind) {
    switch (kind) {
        case COREWEBVIEW2_PERMISSION_KIND_CAMERA: return permissions[kPermissionCamera];
        case COREWEBVIEW2_PERMISSION_KIND_MICROPHONE: return permissions[kPermissionMicrophone];
        case COREWEBVIEW2_PERMISSION_KIND_GEOLOCATION: return permissions[kPermissionGeolocation];
        case COREWEBVIEW2_PERMISSION_KIND_NOTIFICATIONS: return permissions[kPermissionNotifications];
        case COREWEBVIEW2_PERMISSION_KIND_CLIPBOARD_READ: return permissions[kPermissionClipboardRead];
        default: return kWebViewPermissionAsk;
    }
}

static int webViewPermissionPolicy(const Host *host, const std::string &label, COREWEBVIEW2_PERMISSION_KIND kind) {
    const auto *view = webViewPolicy(host, label);
    return permissionForKind(view ? view->permissions : host->webview_permissions, kind);
}

// The profile is shared. A stored answer must not bypass any view that
// answers this kind itself, even if the first view just asks.
static bool resetPermissionKind(const Host *host, COREWEBVIEW2_PERMISSION_KIND kind) {
    if (permissionForKind(host->webview_permissions, kind) != kWebViewPermissionAsk) return true;
    for (size_t i = 0; i < host->webview_policies.count; ++i) {
        if (permissionForKind(host->webview_policies.views[i].permissions, kind) != kWebViewPermissionAsk) return true;
    }
    return false;
}

/* A page's permission request. "ask" leaves the state at its default, so
 * WebView2 shows its own prompt; "allow" and "deny" answer at once and are
 * not saved in the profile, so a later manifest change takes effect. */
static void answerPermissionRequest(const Host *host, const std::string &label, ICoreWebView2PermissionRequestedEventArgs *args) {
    COREWEBVIEW2_PERMISSION_KIND kind = COREWEBVIEW2_PERMISSION_KIND_UNKNOWN_PERMISSION;
    if (FAILED(args->get_PermissionKind(&kind))) return;
    const int policy = webViewPermissionPolicy(host, label, kind);
    if (policy != kWebViewPermissionAllow && policy != kWebViewPermissionDeny) return;
    ComPtr<ICoreWebView2PermissionRequestedEventArgs3> saved;
    if (SUCCEEDED(args->QueryInterface(IID_ICoreWebView2PermissionRequestedEventArgs3, reinterpret_cast<void **>(saved.GetAddressOf()))) && saved)
        saved->put_SavesInProfile(FALSE);
    args->put_State(policy == kWebViewPermissionAllow ? COREWEBVIEW2_PERMISSION_STATE_ALLOW : COREWEBVIEW2_PERMISSION_STATE_DENY);
}

/* SetPermissionState's completion: nothing to do with the result. It is a
 * one-argument handler, which Callback above does not make. */
class PermissionStateSet final : public ICoreWebView2SetPermissionStateCompletedHandler {
public:
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void **object) override {
        if (!object) return E_POINTER;
        if (IsEqualIID(riid, IID_ICoreWebView2SetPermissionStateCompletedHandler) || IsEqualIID(riid, IID_IUnknown)) {
            *object = static_cast<ICoreWebView2SetPermissionStateCompletedHandler *>(this);
            AddRef();
            return S_OK;
        }
        *object = nullptr;
        return E_NOINTERFACE;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return ++refs_; }
    ULONG STDMETHODCALLTYPE Release() override {
        const ULONG refs = --refs_;
        if (refs == 0) delete this;
        return refs;
    }
    HRESULT STDMETHODCALLTYPE Invoke(HRESULT) override { return S_OK; }

private:
    std::atomic<ULONG> refs_{1};
};

/* Once per host, at its first WebView: forget the states the profile saved
 * for the kinds the manifest answers itself ("allow" or "deny"), such as a
 * user's answer to WebView2's prompt from when the manifest still asked.
 * With a saved state WebView2 may stop raising PermissionRequested for that
 * site, and the manifest's answer would never be given. */
static void resetSavedPermissionStates(Host *host, ICoreWebView2 *webview) {
    if (host->permission_states_reset) return;
    host->permission_states_reset = true;
    bool answers = false;
    for (auto kind : {COREWEBVIEW2_PERMISSION_KIND_CAMERA, COREWEBVIEW2_PERMISSION_KIND_MICROPHONE,
                      COREWEBVIEW2_PERMISSION_KIND_GEOLOCATION, COREWEBVIEW2_PERMISSION_KIND_NOTIFICATIONS,
                      COREWEBVIEW2_PERMISSION_KIND_CLIPBOARD_READ})
        answers = answers || resetPermissionKind(host, kind);
    if (!answers) return;
    ComPtr<ICoreWebView2_13> with_profile;
    ComPtr<ICoreWebView2Profile> profile;
    ComPtr<ICoreWebView2Profile4> permissions;
    if (FAILED(webview->QueryInterface(IID_ICoreWebView2_13, reinterpret_cast<void **>(with_profile.GetAddressOf()))) || !with_profile) return;
    if (FAILED(with_profile->get_Profile(&profile)) || !profile) return;
    if (FAILED(profile->QueryInterface(IID_ICoreWebView2Profile4, reinterpret_cast<void **>(permissions.GetAddressOf()))) || !permissions) return;
    std::weak_ptr<HostLifetime> lifetime = host->lifetime;
    permissions->GetNonDefaultPermissionSettings(Callback<ICoreWebView2GetNonDefaultPermissionSettingsCompletedHandler>(
        [host, lifetime, permissions](HRESULT result, ICoreWebView2PermissionSettingCollectionView *settings) -> HRESULT {
            auto token = lifetime.lock();
            if (!token || !token->alive || FAILED(result) || !settings) return S_OK;
            UINT32 count = 0;
            if (FAILED(settings->get_Count(&count))) return S_OK;
            for (UINT32 index = 0; index < count; ++index) {
                ComPtr<ICoreWebView2PermissionSetting> setting;
                if (FAILED(settings->GetValueAtIndex(index, &setting)) || !setting) continue;
                COREWEBVIEW2_PERMISSION_KIND kind = COREWEBVIEW2_PERMISSION_KIND_UNKNOWN_PERMISSION;
                if (FAILED(setting->get_PermissionKind(&kind))) continue;
                if (!resetPermissionKind(host, kind)) continue;
                LPWSTR origin = nullptr;
                if (FAILED(setting->get_PermissionOrigin(&origin)) || !origin) continue;
                ComPtr<ICoreWebView2SetPermissionStateCompletedHandler> done;
                done.Attach(new PermissionStateSet());
                permissions->SetPermissionState(kind, origin, COREWEBVIEW2_PERMISSION_STATE_DEFAULT, done.Get());
                CoTaskMemFree(origin);
            }
            return S_OK;
        }).Get());
}

/* A download's URL as the app sees it: a data: URL without its payload,
 * which can be megabytes long. */
static std::string downloadReportUrl(const std::wstring &uri) {
    if (uri.compare(0, 5, L"data:") == 0) {
        const size_t comma = uri.find(L',');
        if (comma != std::wstring::npos) return narrow(uri.substr(0, comma));
    }
    return narrow(uri);
}

/* path itself when no file has that name, else the first free
 * "name (n).ext" beside it, as browsers number a download. */
static std::wstring uniqueDownloadPath(const std::wstring &path) {
    if (GetFileAttributesW(path.c_str()) == INVALID_FILE_ATTRIBUTES) return path;
    const size_t slash = path.find_last_of(L"\\/");
    const size_t name_start = slash == std::wstring::npos ? 0 : slash + 1;
    size_t dot = path.find_last_of(L'.');
    if (dot == std::wstring::npos || dot <= name_start) dot = path.size();
    const std::wstring stem = path.substr(0, dot);
    const std::wstring extension = path.substr(dot);
    for (int number = 1; number < 10000; ++number) {
        std::wstring candidate = stem + L" (" + std::to_wstring(number) + L")" + extension;
        if (GetFileAttributesW(candidate.c_str()) == INVALID_FILE_ATTRIBUTES) return candidate;
    }
    return path;
}

/* Follow a download that has its destination until it completes or
 * stops, reporting started now and how it ended later. */
static void trackDownload(Host *host, uint64_t id, ComPtr<ICoreWebView2DownloadOperation> operation, uint64_t window_id, const std::string &label, const std::string &url, const std::string &path) {
    reportDownload(host, id, window_id, label, kWebViewDownloadStarted, url, path);
    ActiveDownload active;
    active.operation = operation;
    active.window_id = window_id;
    active.label = label;
    active.url = url;
    active.path = path;
    std::weak_ptr<HostLifetime> lifetime = host->lifetime;
    operation->add_StateChanged(Callback<ICoreWebView2StateChangedEventHandler>(
        [host, id, lifetime](ICoreWebView2DownloadOperation *changed, IUnknown *) -> HRESULT {
            auto token = lifetime.lock();
            if (!token || !token->alive || !changed) return S_OK;
            WebViewCallbackScope scope(host);
            COREWEBVIEW2_DOWNLOAD_STATE state = COREWEBVIEW2_DOWNLOAD_STATE_IN_PROGRESS;
            if (FAILED(changed->get_State(&state)) || state == COREWEBVIEW2_DOWNLOAD_STATE_IN_PROGRESS) return S_OK;
            auto found = host->active_downloads.find(id);
            if (found == host->active_downloads.end()) return S_OK;
            int ended = kWebViewDownloadCompleted;
            if (state == COREWEBVIEW2_DOWNLOAD_STATE_INTERRUPTED) {
                COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON reason = COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON_NONE;
                changed->get_InterruptReason(&reason);
                ended = reason == COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON_USER_CANCELED || reason == COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON_USER_SHUTDOWN
                    ? kWebViewDownloadCancelled
                    : kWebViewDownloadFailed;
            }
            reportDownload(host, id, found->second.window_id, found->second.label, ended, found->second.url, found->second.path);
            changed->remove_StateChanged(found->second.state_token);
            host->active_downloads.erase(found);
            return S_OK;
        }).Get(), &active.state_token);
    host->active_downloads[id] = std::move(active);
}

/* The save dialog of one download's thread: the default folder and name,
 * and Windows' own overwrite prompt. */
static void showDownloadSaveDialog(DownloadPrompt &prompt) {
    IFileSaveDialog *dialog = nullptr;
    if (FAILED(CoCreateInstance(CLSID_FileSaveDialog, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dialog))) || !dialog) return;
    DWORD options = 0;
    if (SUCCEEDED(dialog->GetOptions(&options))) dialog->SetOptions(options | FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST | FOS_OVERWRITEPROMPT);
    IShellItem *folder = nullptr;
    if (!prompt.folder.empty() && SUCCEEDED(SHCreateItemFromParsingName(prompt.folder.c_str(), nullptr, IID_PPV_ARGS(&folder))) && folder) {
        dialog->SetFolder(folder);
        folder->Release();
    }
    if (!prompt.name.empty()) dialog->SetFileName(prompt.name.c_str());
    if (SUCCEEDED(dialog->Show(prompt.owner))) {
        IShellItem *item = nullptr;
        if (SUCCEEDED(dialog->GetResult(&item)) && item) {
            PWSTR chosen = nullptr;
            if (SUCCEEDED(item->GetDisplayName(SIGDN_FILESYSPATH, &chosen)) && chosen) {
                prompt.chosen = chosen;
                CoTaskMemFree(chosen);
            }
            item->Release();
        }
    }
    dialog->Release();
}

/* The prompt a download prompt's thread is running, for
 * downloadPromptCreateHook. */
thread_local DownloadPrompt *t_download_prompt = nullptr;
thread_local DownloadPromptQueue *t_download_prompt_queue = nullptr;

/* A download prompt thread's WH_CALLWNDPROC hook, as dialogCreateHook is
 * for app dialogs: a prompt cancelled before its window existed closes as
 * soon as that window is set up. A cancel after this point finds the
 * window (cancelDownloadPrompt). */
static LRESULT CALLBACK downloadPromptCreateHook(int code, WPARAM wparam, LPARAM lparam) {
    if (code == HC_ACTION && t_download_prompt && t_download_prompt_queue) {
        const CWPSTRUCT *sent = reinterpret_cast<const CWPSTRUCT *>(lparam);
        if (sent->message == WM_INITDIALOG && (GetWindowLongPtrW(sent->hwnd, GWL_STYLE) & WS_CHILD) == 0) {
            std::lock_guard<std::mutex> lock(t_download_prompt_queue->mutex);
            if (t_download_prompt->cancel_requested) PostMessageW(sent->hwnd, WM_CLOSE, 0, 0);
        }
    }
    return CallNextHookEx(nullptr, code, wparam, lparam);
}

/* The dialog a download prompt's thread runs; a test replaces it to
 * answer without showing one. */
using DownloadSaveDialogFn = void (*)(DownloadPrompt &);
DownloadSaveDialogFn g_download_save_dialog = showDownloadSaveDialog;

/* A download prompt's thread: a single-threaded apartment of its own,
 * running the dialog modally, then queueing the answer and waking the
 * loop. A prompt cancelled before it starts never shows. */
static void runDownloadPromptThread(std::shared_ptr<DownloadPromptQueue> queue, std::shared_ptr<DownloadPrompt> prompt) {
    bool cancel_requested = false;
    {
        std::lock_guard<std::mutex> lock(queue->mutex);
        prompt->thread_id = GetCurrentThreadId();
        cancel_requested = prompt->cancel_requested;
    }
    if (!cancel_requested) {
        bool uninitialize = false;
        if (initializeCom(&uninitialize)) {
            t_download_prompt = prompt.get();
            t_download_prompt_queue = queue.get();
            HHOOK hook = SetWindowsHookExW(WH_CALLWNDPROC, downloadPromptCreateHook, nullptr, GetCurrentThreadId());
            g_download_save_dialog(*prompt);
            if (hook) UnhookWindowsHookEx(hook);
            t_download_prompt = nullptr;
            t_download_prompt_queue = nullptr;
            finishCom(uninitialize);
        }
    }
    std::lock_guard<std::mutex> lock(queue->mutex);
    if (prompt->cancel_requested) prompt->chosen.clear();
    prompt->thread_id = 0;
    queue->finished.push_back(prompt);
    if (queue->loop_window) PostMessageW(queue->loop_window, kDownloadPromptMessage, 0, 0);
}

/* A page started a download. Every mode hides WebView2's own download UI:
 * the destination comes from the manifest's webview.downloads, and the app
 * hears each step of the download (reportDownload). */
static void startDownload(Host *host, const std::string &key, ICoreWebView2DownloadStartingEventArgs *args) {
    auto view = host->webviews.find(key);
    if (view == host->webviews.end()) return;
    const uint64_t window_id = view->second.window_id;
    const std::string label = view->second.label;
    ComPtr<ICoreWebView2DownloadOperation> operation;
    if (FAILED(args->get_DownloadOperation(&operation)) || !operation) return;
    std::string url;
    LPWSTR uri = nullptr;
    if (SUCCEEDED(operation->get_Uri(&uri)) && uri) {
        url = downloadReportUrl(uri);
        CoTaskMemFree(uri);
    }
    if (view->second.pending_navigation && url == view->second.pending_url) view->second.interrupted = true;
    std::wstring suggested;
    LPWSTR result_path = nullptr;
    if (SUCCEEDED(args->get_ResultFilePath(&result_path)) && result_path) {
        suggested = result_path;
        CoTaskMemFree(result_path);
    }
    const uint64_t id = host->next_download_id++;
    args->put_Handled(TRUE);
    const auto *policy = webViewPolicy(host, label);
    if (host->webview_downloads == kWebViewDownloadsDeny || suggested.empty() || (policy && !childAllowsUrl(policy, url, &view->second))) {
        args->put_Cancel(TRUE);
        reportDownload(host, id, window_id, label, kWebViewDownloadCancelled, url, std::string());
        return;
    }
    if (host->webview_downloads == kWebViewDownloadsFolder) {
        const std::wstring path = uniqueDownloadPath(suggested);
        if (FAILED(args->put_ResultFilePath(path.c_str()))) {
            args->put_Cancel(TRUE);
            reportDownload(host, id, window_id, label, kWebViewDownloadFailed, url, std::string());
            return;
        }
        trackDownload(host, id, operation, window_id, label, url, narrow(path));
        return;
    }
    PendingDownload pending;
    if (FAILED(args->GetDeferral(&pending.deferral)) || !pending.deferral) {
        args->put_Cancel(TRUE);
        reportDownload(host, id, window_id, label, kWebViewDownloadFailed, url, std::string());
        return;
    }
    auto prompt = std::make_shared<DownloadPrompt>();
    prompt->id = id;
    prompt->window_id = window_id;
    auto window = host->windows.find(window_id);
    prompt->owner = window != host->windows.end() ? window->second.hwnd : nullptr;
    const size_t slash = suggested.find_last_of(L"\\/");
    prompt->folder = slash == std::wstring::npos ? std::wstring() : suggested.substr(0, slash);
    prompt->name = slash == std::wstring::npos ? suggested : suggested.substr(slash + 1);
    pending.prompt = prompt;
    pending.args = args;
    pending.operation = operation;
    pending.window_id = window_id;
    pending.label = label;
    pending.url = url;
    host->pending_downloads[id] = std::move(pending);
    std::thread(runDownloadPromptThread, host->download_prompt_queue, prompt).detach();
}

/* Register the download and permission handlers of one WebView. */
static void installDownloadAndPermissionHandlers(Host *host, const std::string &key, std::weak_ptr<HostLifetime> lifetime, ICoreWebView2 *webview) {
    resetSavedPermissionStates(host, webview);
    EventRegistrationToken permission_token = {};
    webview->add_PermissionRequested(Callback<ICoreWebView2PermissionRequestedEventHandler>(
        [host, key, lifetime](ICoreWebView2 *sender, ICoreWebView2PermissionRequestedEventArgs *args) -> HRESULT {
            auto token = lifetime.lock();
            if (!token || !token->alive || !args) return S_OK;
            WebViewCallbackScope scope(host);
            auto view = host->webviews.find(key);
            if (view != host->webviews.end() && view->second.webview.Get() == sender)
                answerPermissionRequest(host, view->second.label, args);
            return S_OK;
        }).Get(), &permission_token);
    ComPtr<ICoreWebView2_4> downloads;
    if (FAILED(webview->QueryInterface(IID_ICoreWebView2_4, reinterpret_cast<void **>(downloads.GetAddressOf()))) || !downloads) return;
    EventRegistrationToken download_token = {};
    downloads->add_DownloadStarting(Callback<ICoreWebView2DownloadStartingEventHandler>(
        [host, key, lifetime](ICoreWebView2 *, ICoreWebView2DownloadStartingEventArgs *args) -> HRESULT {
            auto token = lifetime.lock();
            if (!token || !token->alive || !args) return S_OK;
            WebViewCallbackScope scope(host);
            startDownload(host, key, args);
            return S_OK;
        }).Get(), &download_token);
}

/* The browser items of WebView2's default context menus, by
 * ICoreWebView2ContextMenuItem name. Measured on runtime 158.0.4370.61 on
 * the page, an input, a link, an image and a selection: back, forward,
 * reload, saveAs, print, openLinkInNewWindow, saveLinkAs, saveImageAs,
 * copyImageLocation and the moreTools submenu. share, createQrCode and
 * webCapture are Edge items other runtime versions may add. Edge's Import
 * passwords item, which an input shows when Edge has saved passwords, has
 * no name of its own ("other"), so its command id picks it; the id is
 * Edge's own and undocumented. Everything else stays: editing, copy,
 * emoji, writing direction and any item this list does not know. */
constexpr INT32 kImportPasswordsCommandId = 52999;
static bool isBrowserContextMenuItem(const wchar_t *name, INT32 command_id, bool inspection) {
    static const wchar_t *const kBrowserItems[] = {
        L"back", L"forward", L"reload", L"saveAs", L"print",
        L"openLinkInNewWindow", L"saveLinkAs", L"saveImageAs", L"copyImageLocation",
        L"moreTools", L"share", L"createQrCode", L"webCapture",
    };
    if (wcscmp(name, L"inspectElement") == 0) return !inspection;
    if (wcscmp(name, L"other") == 0) return command_id == kImportPasswordsCommandId;
    for (const wchar_t *item : kBrowserItems) {
        if (wcscmp(name, item) == 0) return true;
    }
    return false;
}

/* The "edit" context menu: removes the browser items from WebView2's
 * menu, then the separators left with nothing to separate. False when
 * nothing is left to show. */
static bool keepAppContextMenuItems(ICoreWebView2ContextMenuItemCollection *items, bool inspection) {
    UINT32 count = 0;
    if (FAILED(items->get_Count(&count))) return true;
    for (UINT32 index = count; index-- > 0;) {
        ComPtr<ICoreWebView2ContextMenuItem> item;
        if (FAILED(items->GetValueAtIndex(index, &item)) || !item) continue;
        LPWSTR name = nullptr;
        if (FAILED(item->get_Name(&name)) || !name) continue;
        INT32 command_id = -1;
        item->get_CommandId(&command_id);
        const bool browser = isBrowserContextMenuItem(name, command_id, inspection);
        CoTaskMemFree(name);
        if (browser) items->RemoveValueAtIndex(index);
    }
    auto isSeparator = [items](UINT32 index) {
        ComPtr<ICoreWebView2ContextMenuItem> item;
        COREWEBVIEW2_CONTEXT_MENU_ITEM_KIND kind = COREWEBVIEW2_CONTEXT_MENU_ITEM_KIND_COMMAND;
        return SUCCEEDED(items->GetValueAtIndex(index, &item)) && item && SUCCEEDED(item->get_Kind(&kind)) &&
            kind == COREWEBVIEW2_CONTEXT_MENU_ITEM_KIND_SEPARATOR;
    };
    bool shown = false;
    bool after_item = false;
    UINT32 index = 0;
    while (SUCCEEDED(items->get_Count(&count)) && index < count) {
        const bool separator = isSeparator(index);
        if (separator && !after_item && SUCCEEDED(items->RemoveValueAtIndex(index))) continue;
        after_item = !separator;
        shown = shown || !separator;
        index += 1;
    }
    while (SUCCEEDED(items->get_Count(&count)) && count > 0 && isSeparator(count - 1)) {
        if (FAILED(items->RemoveValueAtIndex(count - 1))) break;
    }
    return shown;
}

/* F12 and Ctrl+Shift+I open DevTools, as in Edge and Electron, in a build
 * that allows inspection: WebView2 counts both among its browser keys, so
 * when the app turns those off the host answers these two itself. */
static bool isDevToolsShortcut(UINT virtual_key, bool control, bool shift, bool alt) {
    if (alt) return false;
    if (virtual_key == VK_F12) return !control && !shift;
    return virtual_key == 'I' && control && shift;
}

/* Ctrl+Plus, Ctrl+Minus and Ctrl+0 zoom a WebView whose app turned zoom
 * on. WebView2 counts these among its browser keys, so when the app turns
 * those off the host answers them itself, over the levels Ctrl+wheel steps
 * through. Set by the host, their zoom stays across navigations, where
 * WebView2 resets a Ctrl+wheel zoom. The zoom step: 1 in, -1 out, 0 back
 * to the WebView's own zoom, or kNoZoomShortcut. */
constexpr int kNoZoomShortcut = 2;
static int zoomShortcut(UINT virtual_key, bool control, bool alt) {
    if (!control || alt) return kNoZoomShortcut;
    switch (virtual_key) {
        case VK_OEM_PLUS:
        case VK_ADD:
            return 1;
        case VK_OEM_MINUS:
        case VK_SUBTRACT:
            return -1;
        case '0':
        case VK_NUMPAD0:
            return 0;
        default:
            return kNoZoomShortcut;
    }
}

/* The zoom factor one step in or out from `current`, over Chromium's zoom
 * levels, the ones Ctrl+wheel steps through. */
static double steppedZoomFactor(double current, int step) {
    static const double kLevels[] = {0.25, 1.0 / 3.0, 0.5, 2.0 / 3.0, 0.75, 0.8, 0.9, 1.0, 1.1, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0, 4.0, 5.0};
    constexpr size_t kCount = sizeof(kLevels) / sizeof(kLevels[0]);
    if (step > 0) {
        for (double level : kLevels) {
            if (level > current + 0.001) return level;
        }
        return kLevels[kCount - 1];
    }
    for (size_t index = kCount; index-- > 0;) {
        if (kLevels[index] < current - 0.001) return kLevels[index];
    }
    return kLevels[0];
}

static const wchar_t *nativeSdkBridgeScript() {
    return LR"ZN((function(){
	if(window.zero&&window.zero.invoke&&window.zero.on&&window.zero._emit){return;}
	var pending=new Map();
	var listeners=new Map();
	var pageId=Array.from(crypto.getRandomValues(new Uint32Array(4)),function(n){return n.toString(16).padStart(8,'0');}).join('');var nextId=1;
	function post(message){
	if(window.chrome&&window.chrome.webview&&window.chrome.webview.postMessage){window.chrome.webview.postMessage(message);return;}
	throw new Error('native-sdk bridge transport is unavailable');
	}
	function complete(response){
	var id=response&&response.id!=null?String(response.id):'';
	var entry=pending.get(id);
	if(!entry){return;}
	pending.delete(id);
	if(response.ok){entry.resolve(response.result===undefined?null:response.result);return;}
	var errorInfo=response.error||{};
	var error=new Error(errorInfo.message||'Native command failed');
	error.code=errorInfo.code||'internal_error';
	entry.reject(error);
	}
	function invoke(command,payload){
	if(typeof command!=='string'||command.length===0){return Promise.reject(new TypeError('command must be a non-empty string'));}
	var id=pageId+':'+nextId++;
	var envelope=JSON.stringify({id:id,command:command,payload:payload===undefined?null:payload});
	return new Promise(function(resolve,reject){
	pending.set(id,{resolve:resolve,reject:reject});
	try{post(envelope);}catch(error){pending.delete(id);reject(error);}
	});
	}
	function selector(value){if(value===undefined)return {};return typeof value==='number'?{id:value}:{label:String(value)};}
	function ensureString(value,name){if(typeof value!=='string'||value.length===0){throw new TypeError(name+' must be a non-empty string');}return value;}
	function ensureText(value,name){if(typeof value!=='string'){throw new TypeError(name+' must be a string');}return value;}
	function ensureNumber(value,name){if(typeof value!=='number'||!isFinite(value)){throw new TypeError(name+' must be a finite number');}return value;}
	function commandPayload(value){if(typeof value==='string'){return {name:ensureString(value,'command')};}value=value||{};var name=value.name!=null?value.name:value.id;return {name:ensureString(name,'command')};}
	function validateWebViewSelector(options){if(options.label!=null){ensureString(options.label,'label');}if(options.windowId!=null&&(typeof options.windowId!=='number'||!isFinite(options.windowId)||options.windowId<0||Math.floor(options.windowId)!==options.windowId)){throw new TypeError('windowId must be a non-negative integer');}}
	function framePayload(options){options=options||{};validateWebViewSelector(options);var frame=options.frame||options;return {label:options.label,windowId:options.windowId,url:options.url,frame:{x:frame.x==null?0:ensureNumber(frame.x,'frame.x'),y:frame.y==null?0:ensureNumber(frame.y,'frame.y'),width:ensureNumber(frame.width,'frame.width'),height:ensureNumber(frame.height,'frame.height')}};}
	function createPayload(options){options=options||{};ensureString(options.url,'url');var payload=framePayload(options);if(options.layer!=null){payload.layer=ensureNumber(options.layer,'layer');}if(options.transparent!=null){payload.transparent=!!options.transparent;}if(options.bridge!=null){payload.bridge=!!options.bridge;}if(options.visible!=null){payload.visible=!!options.visible;}return payload;}
	function navigatePayload(options){options=options||{};validateWebViewSelector(options);ensureString(options.url,'url');return {label:options.label,windowId:options.windowId,url:options.url};}
	function closePayload(options){options=options||{};validateWebViewSelector(options);return {label:options.label,windowId:options.windowId};}
	function webviewHandle(info){return Object.freeze(Object.assign({},info,{setFrame:function(frame){return webviews.setFrame({label:info.label,windowId:info.windowId,frame:frame});},navigate:function(url){return webviews.navigate({label:info.label,windowId:info.windowId,url:url});},setZoom:function(zoom){return webviews.setZoom({label:info.label,windowId:info.windowId,zoom:zoom});},setLayer:function(layer){return webviews.setLayer({label:info.label,windowId:info.windowId,layer:layer});},close:function(){return webviews.close({label:info.label,windowId:info.windowId});}}));}
	function validateViewSelector(options){options=options||{};ensureString(options.label,'label');if(options.windowId!=null&&(typeof options.windowId!=='number'||!isFinite(options.windowId)||options.windowId<0||Math.floor(options.windowId)!==options.windowId)){throw new TypeError('windowId must be a non-negative integer');}}
	function viewSelectorPayload(options){if(typeof options==='string'){return {label:ensureString(options,'label')};}options=options||{};validateViewSelector(options);return {label:options.label,windowId:options.windowId};}
	function optionalFramePayload(options){var frame=options.frame||((options.x!=null||options.y!=null||options.width!=null||options.height!=null)?options:null);if(!frame){return null;}return {x:frame.x==null?0:ensureNumber(frame.x,'frame.x'),y:frame.y==null?0:ensureNumber(frame.y,'frame.y'),width:ensureNumber(frame.width,'frame.width'),height:ensureNumber(frame.height,'frame.height')};}
	function viewCreatePayload(options){options=options||{};validateViewSelector(options);ensureString(options.kind,'kind');var payload={label:options.label,kind:options.kind,windowId:options.windowId};var frame=optionalFramePayload(options);if(frame){payload.frame=frame;}if(options.parent!=null){payload.parent=ensureString(options.parent,'parent');}if(options.role!=null){payload.role=ensureText(options.role,'role');}if(options.accessibilityLabel!=null){payload.accessibilityLabel=ensureText(options.accessibilityLabel,'accessibilityLabel');}if(options.text!=null){payload.text=ensureText(options.text,'text');}if(options.command!=null){payload.command=ensureText(options.command,'command');}if(options.url!=null){payload.url=ensureString(options.url,'url');}if(options.layer!=null){payload.layer=ensureNumber(options.layer,'layer');}if(options.visible!=null){payload.visible=!!options.visible;}if(options.enabled!=null){payload.enabled=!!options.enabled;}if(options.transparent!=null){payload.transparent=!!options.transparent;}if(options.bridge!=null){payload.bridge=!!options.bridge;}return payload;}
	function viewPatchPayload(options){options=options||{};validateViewSelector(options);var payload={label:options.label,windowId:options.windowId};var frame=optionalFramePayload(options);if(frame){payload.frame=frame;}if(options.layer!=null){payload.layer=ensureNumber(options.layer,'layer');}if(options.visible!=null){payload.visible=!!options.visible;}if(options.enabled!=null){payload.enabled=!!options.enabled;}if(options.role!=null){payload.role=ensureText(options.role,'role');}if(options.accessibilityLabel!=null){payload.accessibilityLabel=ensureText(options.accessibilityLabel,'accessibilityLabel');}if(options.text!=null){payload.text=ensureText(options.text,'text');}if(options.command!=null){payload.command=ensureText(options.command,'command');}if(options.url!=null){payload.url=ensureString(options.url,'url');}return payload;}
	function viewFramePayload(options){options=options||{};validateViewSelector(options);var frame=options.frame||options;return {label:options.label,windowId:options.windowId,frame:{x:frame.x==null?0:ensureNumber(frame.x,'frame.x'),y:frame.y==null?0:ensureNumber(frame.y,'frame.y'),width:ensureNumber(frame.width,'frame.width'),height:ensureNumber(frame.height,'frame.height')}};}
	function viewVisiblePayload(options){options=options||{};validateViewSelector(options);if(options.visible==null){throw new TypeError('visible is required');}return {label:options.label,windowId:options.windowId,visible:!!options.visible};}
	function viewHandle(info){return Object.freeze(Object.assign({},info,{update:function(patch){return views.update(Object.assign({},patch||{},{label:info.label,windowId:info.windowId}));},setFrame:function(frame){return views.setFrame({label:info.label,windowId:info.windowId,frame:frame});},setVisible:function(visible){return views.setVisible({label:info.label,windowId:info.windowId,visible:visible});},focus:function(){return views.focus({label:info.label,windowId:info.windowId});},close:function(){return views.close({label:info.label,windowId:info.windowId});}}));}
	function on(name,callback){if(typeof callback!=='function'){throw new TypeError('callback must be a function');}var set=listeners.get(name);if(!set){set=new Set();listeners.set(name,set);}set.add(callback);return function(){off(name,callback);};}
	function off(name,callback){var set=listeners.get(name);if(set){set.delete(callback);if(set.size===0){listeners.delete(name);}}}
	function emit(name,detail){var set=listeners.get(name);if(set){Array.from(set).forEach(function(callback){callback(detail);});}window.dispatchEvent(new CustomEvent('native-sdk:'+name,{detail:detail}));}
	var commands=Object.freeze({
	invoke:function(value){return invoke('native-sdk.command.invoke',commandPayload(value));},
	list:function(){return invoke('native-sdk.command.list',{});}
	});
	var windows=Object.freeze({
	create:function(options){return invoke('native-sdk.window.create',options||{});},
	list:function(){return invoke('native-sdk.window.list',{});},
	focus:function(value){return invoke('native-sdk.window.focus',selector(value));},
	minimize:function(value){return invoke('native-sdk.window.minimize',selector(value));},
	maximize:function(value){return invoke('native-sdk.window.maximize',selector(value));},
	unmaximize:function(value){return invoke('native-sdk.window.unmaximize',selector(value));},
	requestClose:function(value){return invoke('native-sdk.window.requestClose',selector(value));},
	close:function(value){return invoke('native-sdk.window.close',selector(value));}
	});
	function parseUpdateStatus(text){
	var status={downgrade:false};
	text.split('\n').forEach(function(line){
	if(line==='downgrade'){status.downgrade=true;return;}
	if(line.indexOf('last updated ')===0){status.lastUpdated=line.slice(13);return;}
	if(line.indexOf('install failed ')===0){status.installFailed=line.slice(15);return;}
	var i=line.indexOf(' '),key=line.slice(0,i),value=line.slice(i+1);
	switch(key){case 'size':case 'received':case 'percent':status[key]=Number(value);break;
	case 'state':case 'installed':case 'channel':case 'version':case 'reason':case 'error':case 'authorization':status[key]=value;break;}
	});return status;}
	var updates=Object.freeze({
	status:function(){return invoke('native-sdk.updates.status',{}).then(parseUpdateStatus);},
	check:function(){return invoke('native-sdk.updates.check',{});},
	download:function(){return invoke('native-sdk.updates.download',{});},
	cancel:function(){return invoke('native-sdk.updates.cancel',{});},
	discard:function(){return invoke('native-sdk.updates.discard',{});},
	notes:function(){return invoke('native-sdk.updates.notes',{});},
	restart:function(){return invoke('native-sdk.updates.restart',{});},
	setChannel:function(name){return invoke('native-sdk.updates.channel',{channel:ensureString(name,'channel')});},
	onStatus:function(callback){if(typeof callback!=='function')throw new TypeError('callback must be a function');return on('updates:status',function(text){callback(parseUpdateStatus(text));});}
	});
	var dialogs=Object.freeze({
	openFile:function(options){return invoke('native-sdk.dialog.openFile',options||{});},
	saveFile:function(options){return invoke('native-sdk.dialog.saveFile',options||{});},
	showMessage:function(options){return invoke('native-sdk.dialog.showMessage',options||{});}
	});
	function clipboardReadPayload(value){value=value||{};return {mimeType:ensureString(value.mimeType||value.type||'text/plain','mimeType')};}
	function clipboardWritePayload(value){if(typeof value==='string'){return {mimeType:'text/plain',data:value};}value=value||{};var data=value.data!=null?value.data:(value.text!=null?value.text:value.value);return {mimeType:ensureString(value.mimeType||value.type||'text/plain','mimeType'),data:ensureText(data,'data')};}
	var clipboard=Object.freeze({
	readText:function(){return invoke('native-sdk.clipboard.readText',{});},
	writeText:function(value){var text=typeof value==='string'?value:(value||{}).text;return invoke('native-sdk.clipboard.writeText',{text:ensureText(text,'text')});},
	read:function(value){return invoke('native-sdk.clipboard.read',clipboardReadPayload(value));},
	write:function(value){return invoke('native-sdk.clipboard.write',clipboardWritePayload(value));}
	});
	var os=Object.freeze({
	openUrl:function(value){var options=typeof value==='string'?{url:value}:(value||{});return invoke('native-sdk.os.openUrl',{url:ensureString(options.url,'url')});},
	showNotification:function(value){var options=typeof value==='string'?{title:value}:(value||{});var payload={title:ensureString(options.title,'title')};if(options.id!=null){payload.id=ensureString(options.id,'id');}if(options.subtitle!=null){payload.subtitle=ensureString(options.subtitle,'subtitle');}if(options.body!=null){payload.body=ensureString(options.body,'body');}if(options.actionLabel!=null){payload.actionLabel=ensureString(options.actionLabel,'actionLabel');}if(options.actionCommand!=null){payload.actionCommand=ensureString(options.actionCommand,'actionCommand');}if(options.activationCommand!=null){payload.activationCommand=ensureString(options.activationCommand,'activationCommand');}return invoke('native-sdk.os.showNotification',payload);},
	revealPath:function(value){var options=typeof value==='string'?{path:value}:(value||{});return invoke('native-sdk.os.revealPath',{path:ensureString(options.path,'path')});},
	addRecentDocument:function(value){var options=typeof value==='string'?{path:value}:(value||{});return invoke('native-sdk.os.addRecentDocument',{path:ensureString(options.path,'path')});},
	clearRecentDocuments:function(){return invoke('native-sdk.os.clearRecentDocuments',{});}
	});
	function credentialPayload(value){value=value||{};return {service:ensureString(value.service,'service'),account:ensureString(value.account,'account')};}
	function credentialSetPayload(value){var payload=credentialPayload(value);payload.secret=ensureString(value.secret!=null?value.secret:value.value,'secret');return payload;}
	var credentials=Object.freeze({
	set:function(value){return invoke('native-sdk.credentials.set',credentialSetPayload(value));},
	get:function(value){return invoke('native-sdk.credentials.get',credentialPayload(value));},
	delete:function(value){return invoke('native-sdk.credentials.delete',credentialPayload(value));}
	});
	function platformFeaturePayload(value){if(typeof value==='string'){return {feature:ensureString(value,'feature')};}value=value||{};return {feature:ensureString(value.feature!=null?value.feature:value.name,'feature')};}
	var platform=Object.freeze({
	supports:function(value){return invoke('native-sdk.platform.supports',platformFeaturePayload(value));},
	webEngine:function(){return invoke('native-sdk.platform.webEngine',{});}
	});
	function zoomPayload(options){options=options||{};validateWebViewSelector(options);return {label:options.label,windowId:options.windowId,zoom:ensureNumber(options.zoom,'zoom')};}
	function layerPayload(options){options=options||{};validateWebViewSelector(options);return {label:options.label,windowId:options.windowId,layer:ensureNumber(options.layer,'layer')};}
	var webviews=Object.freeze({
	create:function(options){return invoke('native-sdk.webview.create',createPayload(options)).then(webviewHandle);},
	list:function(){return invoke('native-sdk.webview.list',{});},
	setFrame:function(options){return invoke('native-sdk.webview.setFrame',framePayload(options));},
	navigate:function(options){return invoke('native-sdk.webview.navigate',navigatePayload(options));},
	goBack:function(options){return invoke('native-sdk.webview.goBack',closePayload(options));},
	goForward:function(options){return invoke('native-sdk.webview.goForward',closePayload(options));},
	reload:function(options){return invoke('native-sdk.webview.reload',closePayload(options));},
	stop:function(options){return invoke('native-sdk.webview.stop',closePayload(options));},
	setZoom:function(options){return invoke('native-sdk.webview.setZoom',zoomPayload(options));},
	setLayer:function(options){return invoke('native-sdk.webview.setLayer',layerPayload(options));},
	close:function(options){return invoke('native-sdk.webview.close',closePayload(options));}
	});
	var views=Object.freeze({
	create:function(options){return invoke('native-sdk.view.create',viewCreatePayload(options)).then(viewHandle);},
	list:function(){return invoke('native-sdk.view.list',{});},
	update:function(options,patch){if(typeof options==='string'){return invoke('native-sdk.view.update',viewPatchPayload(Object.assign({},patch||{},{label:options}))).then(viewHandle);}return invoke('native-sdk.view.update',viewPatchPayload(options)).then(viewHandle);},
	setFrame:function(options){return invoke('native-sdk.view.setFrame',viewFramePayload(options)).then(viewHandle);},
	setVisible:function(options){return invoke('native-sdk.view.setVisible',viewVisiblePayload(options)).then(viewHandle);},
	focus:function(options){return invoke('native-sdk.view.focus',viewSelectorPayload(options)).then(viewHandle);},
	focusNext:function(options){options=options||{};return invoke('native-sdk.view.focusNext',{windowId:options.windowId}).then(viewHandle);},
	focusPrevious:function(options){options=options||{};return invoke('native-sdk.view.focusPrevious',{windowId:options.windowId}).then(viewHandle);},
	close:function(options){return invoke('native-sdk.view.close',viewSelectorPayload(options));}
	});
	)ZN" NATIVE_SDK_LAUNCHES_SOURCE LR"ZN(
	try{Object.defineProperty(window,'zero',{value:Object.freeze({invoke:invoke,app:app,on:on,off:off,commands:commands,windows:windows,updates:updates,dialogs:dialogs,clipboard:clipboard,os:os,credentials:credentials,platform:platform,webviews:webviews,views:views,_complete:complete,_emit:emit}),configurable:false});}catch(error){}
	})();
	)ZN";
}

static RECT webViewRect(const ChildWebView &webview) {
    const double scale = webViewFrameScale(webview);
    RECT rect = {};
    rect.left = 0;
    rect.top = 0;
    rect.right = webViewExtent(webview.width * scale);
    rect.bottom = webViewExtent(webview.height * scale);
    return rect;
}

static void applyWebViewFrame(ChildWebView &webview) {
    if (!webview.hwnd) return;
    const double scale = webViewFrameScale(webview);
    MoveWindow(webview.hwnd, webViewCoord(webview.x * scale), webViewCoord(webview.y * scale), webViewExtent(webview.width * scale), webViewExtent(webview.height * scale), TRUE);
    if (webview.controller) {
        RECT bounds = webViewRect(webview);
        webview.controller->put_Bounds(bounds);
    }
}

static ComPtr<IStream> streamFromBytes(const std::string &bytes) {
    ComPtr<IStream> stream;
    if (bytes.empty()) {
        IStream *raw_stream = nullptr;
        if (SUCCEEDED(CreateStreamOnHGlobal(nullptr, TRUE, &raw_stream))) stream.Attach(raw_stream);
        return stream;
    }

    HGLOBAL memory = GlobalAlloc(GMEM_MOVEABLE, bytes.size());
    if (!memory) return stream;
    void *ptr = GlobalLock(memory);
    if (!ptr) {
        GlobalFree(memory);
        return stream;
    }
    memcpy(ptr, bytes.data(), bytes.size());
    GlobalUnlock(memory);

    IStream *raw_stream = nullptr;
    if (FAILED(CreateStreamOnHGlobal(memory, TRUE, &raw_stream))) {
        GlobalFree(memory);
        return stream;
    }
    stream.Attach(raw_stream);
    return stream;
}

static ComPtr<ICoreWebView2WebResourceResponse> webResourceResponse(ICoreWebView2Environment *environment, int status, const wchar_t *reason, const std::string &mime_type, const std::string &bytes) {
    ComPtr<ICoreWebView2WebResourceResponse> response;
    if (!environment) return response;
    ComPtr<IStream> stream = streamFromBytes(bytes);
    if (!stream) return response;
    std::wstring headers = L"Content-Type: " + widen(mime_type) + L"\r\n";
    environment->CreateWebResourceResponse(stream.Get(), status, reason, headers.c_str(), &response);
    return response;
}

static ComPtr<ICoreWebView2WebResourceResponse> textWebResourceResponse(ICoreWebView2Environment *environment, int status, const wchar_t *reason, const char *message) {
    return webResourceResponse(environment, status, reason, "text/plain", message ? std::string(message) : std::string());
}

/* An IStream over bytes [start, start + length) of an open file, read as
 * WebView2 asks for them, so the host never holds a copy of the file.
 * WebView2 reads response content on a thread of its own: the stream
 * aggregates the free-threaded marshaler so those reads reach it directly,
 * and every read names its file offset under a lock. */
class AssetFileStream final : public IStream {
public:
    /* Takes the file handle, which the stream closes. */
    static ComPtr<IStream> create(HANDLE file, uint64_t start, uint64_t length) {
        ComPtr<IStream> stream;
        AssetFileStream *created = new AssetFileStream(file, start, length);
        if (FAILED(CoCreateFreeThreadedMarshaler(static_cast<IStream *>(created), &created->marshaler_))) created->marshaler_ = nullptr;
        stream.Attach(created);
        return stream;
    }

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void **object) override {
        if (!object) return E_POINTER;
        *object = nullptr;
        if (IsEqualIID(riid, IID_IUnknown) || IsEqualIID(riid, IID_ISequentialStream) || IsEqualIID(riid, IID_IStream)) {
            *object = static_cast<IStream *>(this);
            AddRef();
            return S_OK;
        }
        if (IsEqualIID(riid, IID_IMarshal) && marshaler_) return marshaler_->QueryInterface(riid, object);
        return E_NOINTERFACE;
    }
    ULONG STDMETHODCALLTYPE AddRef() override {
        return refs_.fetch_add(1, std::memory_order_relaxed) + 1;
    }
    ULONG STDMETHODCALLTYPE Release() override {
        ULONG remaining = refs_.fetch_sub(1, std::memory_order_acq_rel) - 1;
        if (remaining == 0) delete this;
        return remaining;
    }

    /* Fewer bytes than asked, with S_OK, at the end of the range (as an
     * HGLOBAL stream answers at its end); the end comes early only when the
     * file shrank after it was opened. */
    HRESULT STDMETHODCALLTYPE Read(void *buffer, ULONG wanted, ULONG *read) override {
        if (read) *read = 0;
        if (!buffer && wanted > 0) return STG_E_INVALIDPOINTER;
        std::lock_guard<std::mutex> lock(mutex_);
        ULONG total = 0;
        while (total < wanted && position_ < length_) {
            const DWORD chunk = static_cast<DWORD>(std::min<uint64_t>(wanted - total, length_ - position_));
            const uint64_t offset = start_ + position_;
            OVERLAPPED at = {};
            at.Offset = static_cast<DWORD>(offset);
            at.OffsetHigh = static_cast<DWORD>(offset >> 32);
            DWORD got = 0;
            if (!ReadFile(file_, static_cast<char *>(buffer) + total, chunk, &got, &at)) {
                if (GetLastError() == ERROR_HANDLE_EOF) break;
                if (read) *read = total;
                return STG_E_READFAULT;
            }
            if (got == 0) break;
            total += got;
            position_ += got;
        }
        if (read) *read = total;
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE Write(const void *, ULONG, ULONG *written) override {
        if (written) *written = 0;
        return STG_E_ACCESSDENIED;
    }
    HRESULT STDMETHODCALLTYPE Seek(LARGE_INTEGER move, DWORD origin, ULARGE_INTEGER *moved) override {
        std::lock_guard<std::mutex> lock(mutex_);
        int64_t base = 0;
        if (origin == STREAM_SEEK_CUR) base = static_cast<int64_t>(position_);
        else if (origin == STREAM_SEEK_END) base = static_cast<int64_t>(length_);
        else if (origin != STREAM_SEEK_SET) return STG_E_INVALIDFUNCTION;
        const int64_t target = base + move.QuadPart;
        if (target < 0) return STG_E_INVALIDFUNCTION;
        position_ = static_cast<uint64_t>(target);
        if (moved) moved->QuadPart = position_;
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE SetSize(ULARGE_INTEGER) override { return STG_E_ACCESSDENIED; }
    HRESULT STDMETHODCALLTYPE CopyTo(IStream *target, ULARGE_INTEGER count, ULARGE_INTEGER *read_total, ULARGE_INTEGER *written_total) override {
        if (read_total) read_total->QuadPart = 0;
        if (written_total) written_total->QuadPart = 0;
        if (!target) return STG_E_INVALIDPOINTER;
        char buffer[64 * 1024];
        uint64_t left = count.QuadPart;
        while (left > 0) {
            ULONG got = 0;
            HRESULT hr = Read(buffer, static_cast<ULONG>(std::min<uint64_t>(left, sizeof(buffer))), &got);
            if (FAILED(hr)) return hr;
            if (got == 0) break;
            if (read_total) read_total->QuadPart += got;
            ULONG put = 0;
            hr = target->Write(buffer, got, &put);
            if (written_total) written_total->QuadPart += put;
            if (FAILED(hr)) return hr;
            left -= got;
        }
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE Commit(DWORD) override { return S_OK; }
    HRESULT STDMETHODCALLTYPE Revert() override { return S_OK; }
    HRESULT STDMETHODCALLTYPE LockRegion(ULARGE_INTEGER, ULARGE_INTEGER, DWORD) override { return STG_E_INVALIDFUNCTION; }
    HRESULT STDMETHODCALLTYPE UnlockRegion(ULARGE_INTEGER, ULARGE_INTEGER, DWORD) override { return STG_E_INVALIDFUNCTION; }
    HRESULT STDMETHODCALLTYPE Stat(STATSTG *stat, DWORD) override {
        if (!stat) return STG_E_INVALIDPOINTER;
        memset(stat, 0, sizeof(*stat));
        stat->type = STGTY_STREAM;
        stat->cbSize.QuadPart = length_;
        stat->grfMode = STGM_READ;
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE Clone(IStream **clone) override {
        if (clone) *clone = nullptr;
        return E_NOTIMPL;
    }

private:
    AssetFileStream(HANDLE file, uint64_t start, uint64_t length) : file_(file), start_(start), length_(length) {}
    ~AssetFileStream() {
        if (marshaler_) marshaler_->Release();
        CloseHandle(file_);
    }

    std::atomic<ULONG> refs_{1};
    IUnknown *marshaler_ = nullptr;
    std::mutex mutex_;
    HANDLE file_;
    uint64_t start_;
    uint64_t length_;
    uint64_t position_ = 0;
};

/* What an asset request asks beyond its URL: HEAD, Range and If-Range. */
struct AssetRequest {
    bool head = false;
    std::string range;
    bool has_if_range = false;
};

static AssetRequest assetRequest(ICoreWebView2WebResourceRequest *request) {
    AssetRequest out;
    if (!request) return out;
    LPWSTR method = nullptr;
    if (SUCCEEDED(request->get_Method(&method)) && method) {
        out.head = wcscmp(method, L"HEAD") == 0;
        CoTaskMemFree(method);
    }
    ComPtr<ICoreWebView2HttpRequestHeaders> headers;
    if (FAILED(request->get_Headers(&headers)) || !headers) return out;
    BOOL contains = FALSE;
    if (SUCCEEDED(headers->Contains(L"Range", &contains)) && contains) {
        LPWSTR value = nullptr;
        if (SUCCEEDED(headers->GetHeader(L"Range", &value)) && value) {
            out.range = narrow(value);
            CoTaskMemFree(value);
        }
    }
    contains = FALSE;
    out.has_if_range = SUCCEEDED(headers->Contains(L"If-Range", &contains)) && contains;
    return out;
}

/* WebView2 reads a response's stream to its end before the page sees any
 * of it: a 600 MB body was read whole, about 5 s, before its headers
 * reached the page. An open-ended range, which is how Chromium's media
 * loader asks (bytes=a-), therefore gets at most this much per answer;
 * the loader asks again from where the answer ended. */
constexpr uint64_t kAssetOpenRangeLimit = 4ull << 20;

static std::wstring resourceHeaders(const native_sdk_resource_reply_t *reply) {
    std::wstring headers;
    if (reply) {
        for (size_t i = 0; i < reply->count; ++i) {
            headers += widen(reply->headers[i].name) + L": " + widen(reply->headers[i].value) + L"\r\n";
        }
    }
    return headers;
}

static ComPtr<ICoreWebView2WebResourceResponse> resourceStatus(ICoreWebView2Environment *environment, int status, const native_sdk_resource_reply_t *reply) {
    ComPtr<ICoreWebView2WebResourceResponse> response;
    const std::wstring headers = L"Content-Length: 0\r\n" + resourceHeaders(reply);
    environment->CreateWebResourceResponse(nullptr, status, status < 500 ? L"Client Error" : L"Server Error", headers.c_str(), &response);
    return response;
}

static ComPtr<ICoreWebView2WebResourceResponse> fileWebResourceResponse(ICoreWebView2Environment *environment,
        const std::wstring &path, const std::string &served_relative, const AssetRequest &asked, const native_sdk_resource_reply_t *reply) {
    /* The handle lives as long as WebView2 holds the stream, so it shares
     * writes and deletes as an open file does on macOS and Linux: a build
     * that rewrites the asset meanwhile is not refused. */
    HANDLE file = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    LARGE_INTEGER size = {};
    if (file == INVALID_HANDLE_VALUE || !GetFileSizeEx(file, &size) || size.QuadPart < 0) {
        if (file != INVALID_HANDLE_VALUE) CloseHandle(file);
        if (reply) return resourceStatus(environment, 404, reply);
        return textWebResourceResponse(environment, 404, L"Not Found", "Asset not found");
    }

    const native_sdk_asset_range_t range = native_sdk_asset_range_resolve(asked.range.data(), asked.range.size(), asked.has_if_range ? 1 : 0, static_cast<uint64_t>(size.QuadPart), kAssetOpenRangeLimit);
    const char *type = reply ? reply->type : (range.status == 416 ? "text/plain" : native_sdk_asset_mime_type(served_relative.data(), served_relative.size()));
    std::wstring headers = L"Content-Type: " + widen(type) + L"\r\nAccept-Ranges: bytes\r\nContent-Length: " + std::to_wstring(range.length) + L"\r\n";
    char content_range[NATIVE_SDK_ASSET_CONTENT_RANGE_MAX];
    if (native_sdk_asset_content_range(range, content_range) > 0) headers += L"Content-Range: " + widen(content_range) + L"\r\n";

    headers += resourceHeaders(reply);
    ComPtr<IStream> stream;
    if (asked.head || range.length == 0) {
        CloseHandle(file);
        stream = streamFromBytes(std::string());
    } else {
        stream = AssetFileStream::create(file, range.start, range.length);
    }
    ComPtr<ICoreWebView2WebResourceResponse> response;
    if (!environment || !stream) return response;
    environment->CreateWebResourceResponse(stream.Get(), range.status, widen(native_sdk_asset_range_reason(range)).c_str(), headers.c_str(), &response);
    return response;
}

/* The asset a request names, or the entry for an unknown route when the
 * view falls back to it: the whole file, one range of it (206), or 416
 * for a range past its end (src/platform/asset_range.h). The body streams
 * from the file. */
static ComPtr<ICoreWebView2WebResourceResponse> assetWebResourceResponse(ICoreWebView2Environment *environment, const ChildWebView &webview, const std::string &uri, ICoreWebView2WebResourceRequest *request) {
    if (!isInternalAssetUrl(webview, uri)) return {};

    std::string relative;
    if (!assetRelativePathFromUrl(uri, webview.asset_entry, &relative)) {
        return textWebResourceResponse(environment, 400, L"Bad Request", "Unsafe asset path");
    }

    std::string served_relative = relative;
    std::wstring path = assetFilePath(webview, served_relative);
    if (!regularFileExists(path) && webview.spa_fallback) {
        served_relative = safeAssetEntryPath(webview.asset_entry);
        path = assetFilePath(webview, served_relative);
    }

    return fileWebResourceResponse(environment, path, served_relative, assetRequest(request), nullptr);
}

struct PendingResource {
    ComPtr<ICoreWebView2Environment> environment;
    ComPtr<ICoreWebView2WebResourceRequestedEventArgs> args;
    ComPtr<ICoreWebView2Deferral> deferral;
    AssetRequest asked;
};

static int postResource(void *context, uint64_t token, native_sdk_resource_deliver_fn) {
    Host *host = static_cast<Host *>(context);
    HWND target = host->loop_window.load(std::memory_order_acquire);
    return target && PostMessageW(target, kResourceReplyMessage, static_cast<uint32_t>(token), static_cast<uint32_t>(token >> 32));
}

static void finishResource(void *, void *context, const native_sdk_resource_reply_t *reply) {
    std::unique_ptr<PendingResource> task(static_cast<PendingResource *>(context));
    ComPtr<ICoreWebView2WebResourceRequest> request;
    if (SUCCEEDED(task->args->get_Request(&request)) && request) {
        // Complete even a retired deferral with an empty local response:
        // never let the reserved URL fall through to the network.
        auto response = reply && reply->path
            ? fileWebResourceResponse(task->environment.Get(), widen(reply->path), {}, task->asked, reply)
            : resourceStatus(task->environment.Get(), reply ? reply->status : 404, reply);
        if (response) task->args->put_Response(response.Get());
    }
    task->deferral->Complete();
}

static void beginResource(Host *host, ChildWebView &view, const char *path, ICoreWebView2Environment *environment,
        ICoreWebView2WebResourceRequestedEventArgs *args, ICoreWebView2WebResourceRequest *request) {
    auto task = std::make_unique<PendingResource>();
    if (FAILED(args->GetDeferral(&task->deferral)) || !task->deferral) {
        auto response = resourceStatus(environment, 500, nullptr);
        if (response) args->put_Response(response.Get());
        return;
    }
    task->environment = environment;
    task->args = args;
    task->asked = assetRequest(request);
    LPWSTR method = nullptr;
    request->get_Method(&method);
    const std::string verb = method ? narrow(method) : "";
    CoTaskMemFree(method);

    ComPtr<ICoreWebView2HttpRequestHeaders> headers;
    ComPtr<ICoreWebView2HttpHeadersCollectionIterator> iter;
    std::vector<std::pair<std::string, std::string>> fields;
    BOOL more = FALSE;
    if (SUCCEEDED(request->get_Headers(&headers)) && headers && SUCCEEDED(headers->GetIterator(&iter)) && iter)
        iter->get_HasCurrentHeader(&more);
    while (more) {
        LPWSTR name = nullptr, value = nullptr;
        if (SUCCEEDED(iter->GetCurrentHeader(&name, &value)) && name && value)
            fields.emplace_back(narrow(name), narrow(value));
        CoTaskMemFree(name);
        CoTaskMemFree(value);
        if (FAILED(iter->MoveNext(&more))) break;
    }
    std::vector<native_sdk_resource_header_t> pairs;
    for (const auto &field : fields) pairs.push_back({field.first.c_str(), field.second.c_str()});
    native_sdk_resource_request_t raw = {view.window_id, view.label.c_str(), verb.c_str(), path, pairs.data(), pairs.size()};
    host->resources->begin(host->resources, &view, task.release(), &raw, postResource, finishResource);
}

/* Navigate to the view's declared content. Returns WebView2's result, or
 * S_OK when the engine is not ready to load yet. */
static HRESULT loadWebViewSource(ChildWebView &webview) {
    if (!webview.webview || (webview.window_drag_regions && !webview.window_drag_script_ready)) return S_OK;
    if (webview.source_kind == 0) {
        std::wstring html = widen(webview.source);
        return webview.webview->NavigateToString(html.c_str());
    }
    std::string target = webview.source_kind == 2
        ? assetEntryUrl(webview)
        : webview.url;
    if (target.empty()) target = "about:blank";
    std::wstring wide_target = widen(target);
    return webview.webview->Navigate(wide_target.c_str());
}

/* WebView2 fails every call on a closed controller with ERROR_INVALID_STATE. */
static bool webViewEngineClosed(HRESULT result) {
    return result == HRESULT_FROM_WIN32(ERROR_INVALID_STATE);
}

static HMODULE webView2Loader() {
    static HMODULE loader = LoadLibraryW(L"WebView2Loader.dll");
    return loader;
}

static CreateEnvironmentFn webView2Factory() {
    HMODULE loader = webView2Loader();
    if (!loader) return nullptr;
    return reinterpret_cast<CreateEnvironmentFn>(GetProcAddress(loader, "CreateCoreWebView2EnvironmentWithOptions"));
}

/* The runtime a new environment would load, found the way environments
 * are created here: no browser folder, so the loader's own search, which
 * honors WEBVIEW2_BROWSER_EXECUTABLE_FOLDER (a fixed-version runtime),
 * the release-channel overrides and policy. Starts no browser process.
 * Empty when no runtime is installed. */
static std::string availableEngineVersion() {
    using VersionFn = HRESULT (STDAPICALLTYPE *)(PCWSTR, LPWSTR *);
    HMODULE loader = webView2Loader();
    if (!loader) return {};
    auto available = reinterpret_cast<VersionFn>(GetProcAddress(loader, "GetAvailableCoreWebView2BrowserVersionString"));
    if (!available) return {};
    LPWSTR version = nullptr;
    const HRESULT hr = available(nullptr, &version);
    std::string text = SUCCEEDED(hr) && version ? narrow(version) : std::string();
    if (version) CoTaskMemFree(version);
    return text;
}

/* The runtime this environment's WebViews run. After an evergreen update
 * a running environment keeps its version until every WebView on it has
 * closed, which is why this, not a fresh lookup, is the answer once a
 * WebView exists. */
static void rememberEngineVersion(Host *host, ICoreWebView2Environment *environment) {
    LPWSTR version = nullptr;
    if (FAILED(environment->get_BrowserVersionString(&version)) || !version) return;
    std::string text = narrow(version);
    CoTaskMemFree(version);
    std::lock_guard<std::mutex> lock(host->engine_version_mutex);
    host->engine_version = std::move(text);
}

static bool webViewDirectoryExists(const std::wstring &path) {
    const DWORD attributes = GetFileAttributesW(path.c_str());
    return attributes != INVALID_FILE_ATTRIBUTES && (attributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
}

/* The folder WebView2 picks when none is given: "<exe>.WebView2" beside
 * the executable. Earlier hosts left their data there. */
static std::wstring webViewLegacyUserDataFolder() {
    std::wstring path(MAX_PATH, L'\0');
    for (;;) {
        const DWORD length = GetModuleFileNameW(nullptr, path.data(), (DWORD)path.size());
        if (length == 0) return std::wstring();
        if (length < path.size()) {
            path.resize(length);
            return path + L".WebView2";
        }
        if (path.size() >= 32768) return std::wstring();
        path.resize(path.size() * 2);
    }
}

/* WebView2 keeps cookies, storage and caches in its user data folder.
 * Its default sits beside the executable, which is read-only under
 * Program Files and is replaced together with the program files when
 * an installed app updates. The app resolves the folder at startup
 * instead (app_dirs.AppData.web_profile) and hands it over after create:
 * by default %LOCALAPPDATA%\<bundle id>\WebView2, next to the Data,
 * Cache, State and Logs folders, or the webview folder of a
 * --native-data-dir root. For the default folder, one left beside the
 * executable by an earlier host moves there once. A folder on another
 * volume cannot be renamed there, so that install keeps its old folder;
 * when the move fails for another reason (another process still has the
 * folder open) this launch keeps the old folder and the next launch
 * tries again. Either way no data is lost. An override root's profile
 * is its own and never adopts that folder. An empty folder (no
 * LOCALAPPDATA or no usable bundle id) leaves WebView2 its default. */
static const wchar_t *webViewUserDataFolder(Host *host) {
    if (host->webview_user_data_folder_resolved) {
        return host->webview_user_data_folder.empty() ? nullptr : host->webview_user_data_folder.c_str();
    }
    host->webview_user_data_folder_resolved = true;
    if (host->web_profile.empty()) return nullptr;
    const std::wstring folder = widen(host->web_profile);
    const size_t parent_end = folder.find_last_of(L"\\/");
    if (parent_end == std::wstring::npos || parent_end == 0) return nullptr;
    const std::wstring app_root = folder.substr(0, parent_end);
    SHCreateDirectoryExW(nullptr, app_root.c_str(), nullptr);
    if (!webViewDirectoryExists(app_root)) return nullptr;

    if (!host->web_profile_isolated && !webViewDirectoryExists(folder)) {
        const std::wstring legacy = webViewLegacyUserDataFolder();
        if (!legacy.empty() && webViewDirectoryExists(legacy) && !MoveFileExW(legacy.c_str(), folder.c_str(), 0)) {
            const DWORD error = GetLastError();
            if (error != ERROR_NOT_SAME_DEVICE) {
                fprintf(stderr, "native-sdk: keeping WebView2 data in %s for this launch; moving it to %s failed (error %lu)\n",
                    narrow(legacy).c_str(), narrow(folder).c_str(), static_cast<unsigned long>(error));
            }
            host->webview_user_data_folder = legacy;
            return host->webview_user_data_folder.c_str();
        }
    }
    host->webview_user_data_folder = folder;
    return host->webview_user_data_folder.c_str();
}

static void cleanupPendingChildWebView(Host *host, const std::string &key) {
    if (!host) return;
    auto found = host->webviews.find(key);
    if (found == host->webviews.end()) return;
    const uint64_t window_id = found->second.window_id;
    cancelViewResources(host, found->second);
    if (found->second.controller) found->second.controller->Close();
    if (found->second.hwnd) DestroyWindow(found->second.hwnd);
    host->webviews.erase(found);
    syncTopResizeStrip(host, window_id);
}

static void failWindowDragInitialization(Host *host, const std::string &key, HRESULT result) {
    auto found = host->webviews.find(key);
    if (found != host->webviews.end() && found->second.window_drag_regions && !found->second.relaunched) {
        fprintf(stderr, "native-sdk: window-drag WebView initialization failed for %s (0x%08lx)\n",
            key.c_str(), static_cast<unsigned long>(result));
        host->window_drag_initialization_failed = true;
    }
}

/* The view's engine did not start: report launch_failed with the HRESULT
 * and keep the view, so a reload can try again. A retry does not wait for
 * BrowserProcessExited: a browser that never started, or one other views
 * still use, never raises it. A failure caused by a browser that is still
 * exiting can make the retry fail once more; the runtime's recovery
 * interval bounds that. */
static void failChildWebViewLaunch(Host *host, const std::string &key, HRESULT result) {
    auto found = host->webviews.find(key);
    if (found == host->webviews.end()) return;
    ChildWebView &webview = found->second;
    cancelViewResources(host, webview);
    if (webview.controller) webview.controller->Close();
    webview.request_sent.Reset();
    webview.response_received.Reset();
    webview.loading_failed.Reset();
    webview.navigation_evidence = {};
    webview.controller.Reset();
    webview.webview.Reset();
    webview.environment.Reset();
    webview.creating = false;
    webview.window_drag_script_ready = false;
    webview.browser_released = true;
    DeferredWebViewEvent event;
    event.kind = DeferredWebViewEvent::Kind::ProcessGone;
    event.window_id = webview.window_id;
    event.view_key = key;
    event.label = webview.label;
    event.generation = webview.engine_generation;
    event.process = kWebViewProcessBrowser;
    event.reason = kWebViewGoneLaunchFailed;
    event.has_process_code = true;
    event.process_code = static_cast<int64_t>(static_cast<uint32_t>(result));
    event.timestamp_ns = gpuTimestampNs();
    event.failed_launch = true;
    queueWebViewEvent(host, std::move(event));
}

/* Window-drag setup failed after the engine started. On a view's first
 * creation this stops the app, as it always has. After a relaunch it is one
 * more lost engine: report it like a failed launch and keep the view. */
static void failWindowDragSetup(Host *host, const std::string &key, HRESULT result) {
    auto found = host->webviews.find(key);
    if (found != host->webviews.end() && found->second.relaunched) {
        failChildWebViewLaunch(host, key, result);
        return;
    }
    host->window_drag_initialization_failed = true;
    cleanupPendingChildWebView(host, key);
}

static int webViewGoneReason(COREWEBVIEW2_PROCESS_FAILED_REASON reason) {
    switch (reason) {
        case COREWEBVIEW2_PROCESS_FAILED_REASON_CRASHED: return kWebViewGoneCrashed;
        /* WebView2 ended the process itself, for a hang or on request. */
        case COREWEBVIEW2_PROCESS_FAILED_REASON_UNRESPONSIVE:
        case COREWEBVIEW2_PROCESS_FAILED_REASON_TERMINATED: return kWebViewGoneKilled;
        case COREWEBVIEW2_PROCESS_FAILED_REASON_OUT_OF_MEMORY: return kWebViewGoneOutOfMemory;
        case COREWEBVIEW2_PROCESS_FAILED_REASON_LAUNCH_FAILED: return kWebViewGoneLaunchFailed;
        /* The browser shut down because its user data folder was deleted. */
        case COREWEBVIEW2_PROCESS_FAILED_REASON_PROFILE_DELETED: return kWebViewGoneExited;
        default: return kWebViewGoneUnknown;
    }
}

/* A page asked for a new window: a target=_blank link, window.open, or a
 * Ctrl, Shift or middle click. WebViews open none of their own. An external
 * URL that security.navigation.external_links allows goes to the system
 * browser, as it would from the page itself; anything else is dropped with a
 * note on stderr. Only the origin is printed, since query strings can carry
 * tokens. A blob: URL is judged by the origin inside it. */
static void refuseNewWindow(Host *host, const ChildWebView *webview, const std::wstring &uri_wide) {
    const std::string uri = narrow(uri_wide);
    const std::string policy_uri = uri.rfind("blob:", 0) == 0 ? uri.substr(5) : uri;
    const bool blank = policy_uri.empty() || policy_uri.rfind("about:", 0) == 0;
    const auto *policy = webview ? webViewPolicy(host, webview->label) : nullptr;
    const bool own = policy ? childAllowsUrl(policy, uri, webview)
                            : blank || (webview && isInternalAssetUrl(*webview, policy_uri)) || policyListMatches(host->allowed_origins, policy_uri);
    if (!own && host->external_link_action == 1 && externalListMatches(host->allowed_external_urls, uri)) {
        DeferredWebViewEvent event;
        event.kind = DeferredWebViewEvent::Kind::OpenExternal;
        event.url = uri_wide;
        queueWebViewEvent(host, std::move(event));
        return;
    }
    const std::string shown = blank ? (policy_uri.empty() ? std::string("about:blank") : policy_uri) : originForUrl(policy_uri);
    if (own)
        fprintf(stderr, "native-sdk: blocked a new window for %s: WebViews open no windows of their own; open app windows through the window API\n", shown.c_str());
    else
        fprintf(stderr, "native-sdk: blocked a new window for %s: security.navigation.external_links does not allow it\n", shown.c_str());
}

static void reportNavigation(Host *host, const std::string &key, ChildWebView &view, bool read_source = false) {
    if (!view.webview || view.label == "main") return;
    if (read_source && view.committed && !view.pending_navigation && !view.load_error) {
        LPWSTR source = nullptr;
        if (SUCCEEDED(view.webview->get_Source(&source)) && source) {
            view.reported_url = narrow(source);
            CoTaskMemFree(source);
        }
        view.webview->get_CanGoBack(&view.reported_back);
        view.webview->get_CanGoForward(&view.reported_forward);
    }
    auto event = navigationSnapshot(key, view);
    // SourceChanged can precede HistoryChanged. Coalesce only the flags,
    // never a load transition, title change or failure.
    if (!host->webview_events.empty()) {
        auto &last = host->webview_events.back();
        if (last.kind == event.kind && last.view_key == key && last.generation == event.generation &&
            last.webview_url == event.webview_url && last.webview_loading == event.webview_loading &&
            last.webview_title == event.webview_title && last.webview_error_reason == event.webview_error_reason &&
            last.webview_error_url == event.webview_error_url) {
            last.can_go_back = event.can_go_back;
            last.can_go_forward = event.can_go_forward;
            return;
        }
    }
    queueWebViewEvent(host, std::move(event));
}

// The WebView2 completion can omit the HTTP status and arrive before
// DownloadStarting. Keep just the current document's network metadata.
static void observeWebViewRequests(Host *host, const std::string &key, ChildWebView &view) {
    const auto generation = view.engine_generation;
    std::weak_ptr<HostLifetime> lifetime = host->lifetime;
    using Evidence = WebViewNavigationEvidence;
    auto listen = [&](LPCWSTR name, ComPtr<ICoreWebView2DevToolsProtocolEventReceiver> &receiver,
                      void (Evidence::*record)(std::wstring_view)) {
        if (FAILED(view.webview->GetDevToolsProtocolEventReceiver(name, receiver.GetAddressOf())) || !receiver) return false;
        EventRegistrationToken token{};
        auto handler = Callback<ICoreWebView2DevToolsProtocolEventReceivedEventHandler>(
            [host, key, generation, lifetime, record](ICoreWebView2 *, ICoreWebView2DevToolsProtocolEventReceivedEventArgs *args) -> HRESULT {
                auto alive = lifetime.lock();
                if (!alive || !alive->alive || !args) return S_OK;
                WebViewCallbackScope scope(host);
                auto it = host->webviews.find(key);
                if (it == host->webviews.end() || it->second.engine_generation != generation ||
                    !it->second.pending_navigation) return S_OK;
                LPWSTR json = nullptr;
                if (SUCCEEDED(args->get_ParameterObjectAsJson(&json)) && json)
                    (it->second.navigation_evidence.*record)(json);
                CoTaskMemFree(json);
                return S_OK;
            });
        return SUCCEEDED(receiver->add_DevToolsProtocolEventReceived(handler.Get(), &token));
    };
    if (!listen(L"Network.requestWillBeSent", view.request_sent, &Evidence::requestWillBeSent) ||
        !listen(L"Network.loadingFailed", view.loading_failed, &Evidence::loadingFailed)) return;
    listen(L"Network.responseReceived", view.response_received, &Evidence::responseReceived);
    auto done = Callback<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler>(
        [](HRESULT, LPCWSTR) -> HRESULT { return S_OK; });
    view.webview->CallDevToolsProtocolMethod(L"Network.enable",
        LR"({"maxTotalBufferSize":0,"maxResourceBufferSize":0,"maxPostDataSize":0})", done.Get());
}

// Keep the getter outcomes separate from UNKNOWN (0) and HTTP 0. The
// navigation harness logs these same reads, including on older runtimes.
struct WebViewCompletion {
    BOOL success = FALSE;
    COREWEBVIEW2_WEB_ERROR_STATUS status = COREWEBVIEW2_WEB_ERROR_STATUS_UNKNOWN;
    int http = 0;
    HRESULT success_hr, status_hr, http_hr;

    explicit WebViewCompletion(ICoreWebView2NavigationCompletedEventArgs *args) {
        success_hr = args->get_IsSuccess(&success);
        if (FAILED(success_hr)) success = FALSE;
        status_hr = args->get_WebErrorStatus(&status);
        if (FAILED(status_hr)) {
            fprintf(stderr, "native-sdk: WebView2 get_WebErrorStatus failed (0x%08lx)\n", static_cast<unsigned long>(status_hr));
            status = COREWEBVIEW2_WEB_ERROR_STATUS_UNKNOWN;
        }
        ComPtr<ICoreWebView2NavigationCompletedEventArgs2> details;
        http_hr = args->QueryInterface(IID_ICoreWebView2NavigationCompletedEventArgs2,
            reinterpret_cast<void **>(details.GetAddressOf()));
        if (SUCCEEDED(http_hr)) http_hr = details->get_HttpStatusCode(&http);
        if (FAILED(http_hr)) http = 0;
    }
};

static int webViewLoadError(COREWEBVIEW2_WEB_ERROR_STATUS status, int http, WebViewDocumentResult result) {
    switch (status) {
        case COREWEBVIEW2_WEB_ERROR_STATUS_UNKNOWN:
            return http == 0 && result == WebViewDocumentResult::refused
                ? NATIVE_SDK_WEBVIEW_ERROR_NETWORK : NATIVE_SDK_WEBVIEW_ERROR_OTHER;
        case COREWEBVIEW2_WEB_ERROR_STATUS_OPERATION_CANCELED: return 0;
        case COREWEBVIEW2_WEB_ERROR_STATUS_HOST_NAME_NOT_RESOLVED: return NATIVE_SDK_WEBVIEW_ERROR_HOST_NOT_FOUND;
        case COREWEBVIEW2_WEB_ERROR_STATUS_TIMEOUT: return NATIVE_SDK_WEBVIEW_ERROR_TIMEOUT;
        case COREWEBVIEW2_WEB_ERROR_STATUS_CERTIFICATE_COMMON_NAME_IS_INCORRECT:
        case COREWEBVIEW2_WEB_ERROR_STATUS_CERTIFICATE_EXPIRED:
        case COREWEBVIEW2_WEB_ERROR_STATUS_CLIENT_CERTIFICATE_CONTAINS_ERRORS:
        case COREWEBVIEW2_WEB_ERROR_STATUS_CERTIFICATE_REVOKED:
        case COREWEBVIEW2_WEB_ERROR_STATUS_CERTIFICATE_IS_INVALID: return NATIVE_SDK_WEBVIEW_ERROR_CERTIFICATE;
        // A connection closed before the first response byte arrives
        // produces WebErrorStatus 8 with no HTTP status.
        case COREWEBVIEW2_WEB_ERROR_STATUS_ERROR_HTTP_INVALID_SERVER_RESPONSE:
            return http == 0 ? NATIVE_SDK_WEBVIEW_ERROR_NETWORK : NATIVE_SDK_WEBVIEW_ERROR_OTHER;
        case COREWEBVIEW2_WEB_ERROR_STATUS_CONNECTION_ABORTED:
            // WebView2 also reports 9/0 when a download or HTTP 204 cancels
            // navigation. A transport abort or missing evidence stays network.
            if (result == WebViewDocumentResult::attachment || result == WebViewDocumentResult::no_content ||
                result == WebViewDocumentResult::cancelled) return 0;
            return NATIVE_SDK_WEBVIEW_ERROR_NETWORK;
        case COREWEBVIEW2_WEB_ERROR_STATUS_SERVER_UNREACHABLE:
        case COREWEBVIEW2_WEB_ERROR_STATUS_CONNECTION_RESET:
        case COREWEBVIEW2_WEB_ERROR_STATUS_DISCONNECTED:
        case COREWEBVIEW2_WEB_ERROR_STATUS_CANNOT_CONNECT: return NATIVE_SDK_WEBVIEW_ERROR_NETWORK;
        default: return NATIVE_SDK_WEBVIEW_ERROR_OTHER;
    }
}

static void readWebViewTitle(Host *host, const std::string &key, ChildWebView &view) {
    if (!view.committed || view.pending_navigation || view.load_error) return;
    const auto request = ++view.title_request, generation = view.engine_generation;
    std::weak_ptr<HostLifetime> lifetime = host->lifetime;
    requestWebViewTitle(view.webview.Get(), Callback<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler>(
        [host, key, lifetime, generation, request](HRESULT hr, LPCWSTR result) -> HRESULT {
            auto alive = lifetime.lock();
            if (!alive || !alive->alive || FAILED(hr) || !result) return S_OK;
            WebViewCallbackScope scope(host);
            auto it = host->webviews.find(key);
            if (it == host->webviews.end() || it->second.engine_generation != generation ||
                it->second.title_request != request || it->second.pending_navigation || it->second.load_error) return S_OK;
            std::wstring title;
            if (webViewTitleValue(result, title)) {
                it->second.reported_title = narrow(title);
                reportNavigation(host, key, it->second, true);
            }
            return S_OK;
        }).Get());
}

static void reportWebViewCompletion(Host *host, const std::string &key, ChildWebView &child, const WebViewCompletion &result) {
    // Only failures before the document switch count.
    if (child.pending_navigation && !result.success && !child.interrupted && result.http != 204) {
        child.load_error = webViewLoadError(result.status, result.http, child.navigation_evidence.result);
        if (child.load_error) child.failed_url = child.pending_url;
    }
    child.pending_navigation = child.loading_navigation = 0;
    reportNavigation(host, key, child, !!result.success);
    if (result.success) readWebViewTitle(host, key, child);
}

static void completeWebViewNavigation(Host *host, const std::string &key, ChildWebView &child, const WebViewCompletion &result) {
    // Query the root frame only for ambiguous failures. This also gives
    // pending response and cancellation notifications time to arrive.
    const bool ambiguous = result.status == COREWEBVIEW2_WEB_ERROR_STATUS_UNKNOWN ||
        result.status == COREWEBVIEW2_WEB_ERROR_STATUS_CONNECTION_ABORTED;
    if (child.pending_navigation && !result.success && !child.interrupted && ambiguous && !result.http && child.loading_failed) {
        const auto generation = child.engine_generation;
        const auto id = child.loading_navigation;
        std::weak_ptr<HostLifetime> lifetime = host->lifetime;
        auto read_frame = Callback<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler>(
            [host, key, lifetime, generation, id, result](HRESULT hr, LPCWSTR json) -> HRESULT {
                auto alive = lifetime.lock();
                if (!alive || !alive->alive) return S_OK;
                WebViewCallbackScope scope(host);
                auto it = host->webviews.find(key);
                if (it == host->webviews.end() || it->second.engine_generation != generation ||
                    it->second.loading_navigation != id) return S_OK;
                auto &view = it->second;
                if (SUCCEEDED(hr) && json)
                    view.navigation_evidence.readFrameTree(json);
                reportWebViewCompletion(host, key, view, result);
                return S_OK;
            });
        if (SUCCEEDED(child.webview->CallDevToolsProtocolMethod(
                L"Page.getFrameTree", L"{}", read_frame.Get()))) return;
    }
    reportWebViewCompletion(host, key, child, result);
}

/* Start the view's engine. A failure returned here happened before any
 * callback was queued; later failures arrive through failChildWebViewLaunch. */
static HRESULT createChildWebView(Host *host, const std::string &key) {
    auto factory = webView2Factory();
    if (!factory) return HRESULT_FROM_WIN32(ERROR_MOD_NOT_FOUND);
    auto found = host->webviews.find(key);
    if (found == host->webviews.end() || !found->second.hwnd) return E_INVALIDARG;
    HWND parent = found->second.hwnd;
    const uint64_t generation = found->second.engine_generation;
    found->second.creating = true;
    found->second.browser_released = false;
    found->second.committed = false;
    found->second.pending_navigation = found->second.loading_navigation = 0;
    std::weak_ptr<HostLifetime> lifetime = host->lifetime;
    HRESULT hr = factory(nullptr, webViewUserDataFolder(host), nullptr, Callback<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler>(
        [host, key, parent, lifetime, generation](HRESULT result, ICoreWebView2Environment *environment) -> HRESULT {
            auto token = lifetime.lock();
            if (!token) return S_OK;
            if (!token->alive) return S_OK;
            WebViewCallbackScope scope(host);
            auto found = host->webviews.find(key);
            if (found == host->webviews.end() || found->second.hwnd != parent || found->second.engine_generation != generation || !IsWindow(parent)) return S_OK;
            if (FAILED(result) || !environment) {
                failWindowDragInitialization(host, key, FAILED(result) ? result : E_FAIL);
                failChildWebViewLaunch(host, key, FAILED(result) ? result : E_FAIL);
                return result;
            }
            ComPtr<ICoreWebView2Environment> environment_ref = environment;
            found->second.environment = environment_ref;
            rememberEngineVersion(host, environment);
            /* After a browser exit, a replacement environment may start
             * only once the old browser process has released the user
             * data folder. Without Environment5 the release cannot be
             * observed, so a relaunch does not wait. */
            ComPtr<ICoreWebView2Environment5> exit_source;
            EventRegistrationToken browser_exit_token = {};
            const bool observes_release =
                SUCCEEDED(environment->QueryInterface(IID_ICoreWebView2Environment5, reinterpret_cast<void **>(exit_source.GetAddressOf()))) && exit_source &&
                SUCCEEDED(exit_source->add_BrowserProcessExited(Callback<ICoreWebView2BrowserProcessExitedEventHandler>(
                    [host, key, lifetime, generation](ICoreWebView2Environment *, ICoreWebView2BrowserProcessExitedEventArgs *args) -> HRESULT {
                        auto token = lifetime.lock();
                        if (!token || !token->alive) return S_OK;
                        WebViewCallbackScope scope(host);
                        COREWEBVIEW2_BROWSER_PROCESS_EXIT_KIND exit_kind = COREWEBVIEW2_BROWSER_PROCESS_EXIT_KIND_FAILED;
                        UINT32 exited_pid = 0;
                        if (args) {
                            args->get_BrowserProcessExitKind(&exit_kind);
                            args->get_BrowserProcessId(&exited_pid);
                        }
                        DeferredWebViewEvent event;
                        event.kind = DeferredWebViewEvent::Kind::BrowserReleased;
                        event.view_key = key;
                        event.generation = generation;
                        event.browser_pid = exited_pid;
                        /* Used only if this exit has to report the loss. A
                         * failed exit normally reports through ProcessFailed
                         * first, with its reason and exit code. */
                        event.reason = exit_kind == COREWEBVIEW2_BROWSER_PROCESS_EXIT_KIND_NORMAL ? kWebViewGoneExited : kWebViewGoneUnknown;
                        event.timestamp_ns = gpuTimestampNs();
                        queueWebViewEvent(host, std::move(event));
                        return S_OK;
                    }).Get(), &browser_exit_token));
            if (!observes_release) found->second.browser_released = true;
            HRESULT controller_request = environment->CreateCoreWebView2Controller(parent, Callback<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler>(
                [host, key, lifetime, environment_ref, generation](HRESULT controller_result, ICoreWebView2Controller *controller) -> HRESULT {
                    auto token = lifetime.lock();
                    if (!token) {
                        if (controller) controller->Close();
                        return S_OK;
                    }
                    if (!token->alive) {
                        if (controller) controller->Close();
                        return S_OK;
                    }
                    WebViewCallbackScope scope(host);
                    auto found = host->webviews.find(key);
                    if (found == host->webviews.end() || found->second.engine_generation != generation) {
                        if (controller) controller->Close();
                        return S_OK;
                    }
                    if (FAILED(controller_result) || !controller) {
                        failWindowDragInitialization(host, key, FAILED(controller_result) ? controller_result : E_FAIL);
                        failChildWebViewLaunch(host, key, FAILED(controller_result) ? controller_result : E_FAIL);
                        return FAILED(controller_result) ? controller_result : E_FAIL;
                    }
                    found->second.controller = controller;
                    HRESULT core_result = controller->get_CoreWebView2(&found->second.webview);
                    if (FAILED(core_result) || !found->second.webview) {
                        failWindowDragInitialization(host, key, FAILED(core_result) ? core_result : E_NOINTERFACE);
                        failChildWebViewLaunch(host, key, FAILED(core_result) ? core_result : E_NOINTERFACE);
                        return FAILED(core_result) ? core_result : E_NOINTERFACE;
                    }
                    found->second.creating = false;
                    UINT32 browser_pid = 0;
                    if (SUCCEEDED(found->second.webview->get_BrowserProcessId(&browser_pid))) found->second.browser_pid = browser_pid;
                    /* Only the main document's engine matters here: GPU and
                     * utility processes restart on their own, a subframe
                     * renderer leaves the document alive, and a hung renderer
                     * has not exited. */
                    EventRegistrationToken process_token = {};
                    found->second.webview->add_ProcessFailed(Callback<ICoreWebView2ProcessFailedEventHandler>(
                        [host, key, lifetime, generation](ICoreWebView2 *, ICoreWebView2ProcessFailedEventArgs *args) -> HRESULT {
                            auto token = lifetime.lock();
                            if (!token || !token->alive || !args) return S_OK;
                            WebViewCallbackScope scope(host);
                            auto failed = host->webviews.find(key);
                            if (failed == host->webviews.end() || failed->second.engine_generation != generation) return S_OK;
                            COREWEBVIEW2_PROCESS_FAILED_KIND kind = COREWEBVIEW2_PROCESS_FAILED_KIND_UNKNOWN_PROCESS_EXITED;
                            if (FAILED(args->get_ProcessFailedKind(&kind))) return S_OK;
                            if (kind != COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED && kind != COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_EXITED) return S_OK;
                            DeferredWebViewEvent event;
                            event.kind = DeferredWebViewEvent::Kind::ProcessGone;
                            event.window_id = failed->second.window_id;
                            event.view_key = key;
                            event.label = failed->second.label;
                            event.generation = generation;
                            event.process = kind == COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED ? kWebViewProcessBrowser : kWebViewProcessContent;
                            event.reason = kWebViewGoneUnknown;
                            event.timestamp_ns = gpuTimestampNs();
                            ComPtr<ICoreWebView2ProcessFailedEventArgs2> details;
                            if (SUCCEEDED(args->QueryInterface(IID_ICoreWebView2ProcessFailedEventArgs2, reinterpret_cast<void **>(details.GetAddressOf()))) && details) {
                                COREWEBVIEW2_PROCESS_FAILED_REASON reason = COREWEBVIEW2_PROCESS_FAILED_REASON_UNEXPECTED;
                                if (SUCCEEDED(details->get_Reason(&reason))) event.reason = webViewGoneReason(reason);
                                int exit_code = 0;
                                if (SUCCEEDED(details->get_ExitCode(&exit_code))) {
                                    event.has_process_code = true;
                                    event.process_code = exit_code;
                                }
                            }
                            queueWebViewEvent(host, std::move(event));
                            return S_OK;
                        }).Get(), &process_token);
                    RECT bounds = webViewRect(found->second);
                    controller->put_Bounds(bounds);
                    controller->put_ZoomFactor(found->second.zoom);
                    controller->put_IsVisible(found->second.visible ? TRUE : FALSE);
                    EventRegistrationToken focus_token = {};
                    controller->add_GotFocus(Callback<ICoreWebView2FocusChangedEventHandler>(
                        [host, key, lifetime](ICoreWebView2Controller *, IUnknown *) -> HRESULT {
                            auto token = lifetime.lock();
                            if (!token) return S_OK;
                            if (!token->alive || !host->callback) return S_OK;
                            WebViewCallbackScope scope(host);
                            auto focused = host->webviews.find(key);
                            if (focused == host->webviews.end()) return S_OK;
                            DeferredWebViewEvent event;
                            event.kind = DeferredWebViewEvent::Kind::Focus;
                            event.window_id = focused->second.window_id;
                            event.view_key = key;
                            event.label = focused->second.label;
                            queueWebViewEvent(host, std::move(event));
                            return S_OK;
                        }).Get(), &focus_token);
                    if (found->second.webview) {
                        applyAppWebViewSettings(host, found->second.webview.Get());
                        installDownloadAndPermissionHandlers(host, key, lifetime, found->second.webview.Get());
                        ComPtr<ICoreWebView2_11> menus;
                        if (host->webview_context_menu == kWebViewContextMenuEdit &&
                            SUCCEEDED(found->second.webview->QueryInterface(IID_ICoreWebView2_11, reinterpret_cast<void **>(menus.GetAddressOf()))) && menus) {
                            EventRegistrationToken menu_token = {};
                            menus->add_ContextMenuRequested(Callback<ICoreWebView2ContextMenuRequestedEventHandler>(
                                [host, lifetime](ICoreWebView2 *, ICoreWebView2ContextMenuRequestedEventArgs *args) -> HRESULT {
                                    auto token = lifetime.lock();
                                    if (!token || !token->alive || !args) return S_OK;
                                    WebViewCallbackScope scope(host);
                                    ComPtr<ICoreWebView2ContextMenuItemCollection> items;
                                    if (FAILED(args->get_MenuItems(&items)) || !items) return S_OK;
                                    if (!keepAppContextMenuItems(items.Get(), host->webview_inspection)) args->put_Handled(TRUE);
                                    return S_OK;
                                }).Get(), &menu_token);
                        }
                        if (found->second.window_drag_regions) {
                            ComPtr<ICoreWebView2Settings> settings;
                            ComPtr<ICoreWebView2Settings9> regions;
                            HRESULT drag_result = found->second.webview->get_Settings(&settings);
                            if (SUCCEEDED(drag_result) && settings)
                                drag_result = settings->QueryInterface(IID_ICoreWebView2Settings9,
                                    reinterpret_cast<void **>(regions.GetAddressOf()));
                            if (SUCCEEDED(drag_result) && regions)
                                drag_result = regions->put_IsNonClientRegionSupportEnabled(TRUE);
                            if (FAILED(drag_result) || !regions) {
                                fprintf(stderr, "native-sdk: window-drag initialization failed for %s (0x%08lx)\n",
                                    key.c_str(), static_cast<unsigned long>(drag_result));
                                failWindowDragSetup(host, key, FAILED(drag_result) ? drag_result : E_NOINTERFACE);
                                return FAILED(drag_result) ? drag_result : E_NOINTERFACE;
                            }
                            // Navigation waits for successful registration: document-start
                            // installation must include the very first document.
                            const std::wstring drag_script = widen(NATIVE_SDK_WINDOW_DRAG_SOURCE "(true);");
                            const uint64_t drag_generation = found->second.engine_generation;
                            HRESULT script_result = found->second.webview->AddScriptToExecuteOnDocumentCreated(
                                drag_script.c_str(), Callback<ICoreWebView2AddScriptToExecuteOnDocumentCreatedCompletedHandler>(
                                    [host, key, lifetime, drag_generation](HRESULT result, LPCWSTR) -> HRESULT {
                                        auto token = lifetime.lock();
                                        if (!token) return S_OK;
                                        if (!token->alive) return S_OK;
                                        WebViewCallbackScope scope(host);
                                        auto current = host->webviews.find(key);
                                        if (current == host->webviews.end() || current->second.engine_generation != drag_generation) return S_OK;
                                        if (FAILED(result)) {
                                            fprintf(stderr, "native-sdk: window-drag script registration failed for %s\n", key.c_str());
                                            failWindowDragSetup(host, key, result);
                                        } else {
                                            current->second.window_drag_script_ready = true;
                                            loadWebViewSource(current->second);
                                        }
                                        return S_OK;
                                    }).Get());
                            if (FAILED(script_result)) {
                                failWindowDragSetup(host, key, script_result);
                                return script_result;
                            }
                        }
                        if (found->second.bridge_enabled) {
                            found->second.webview->AddScriptToExecuteOnDocumentCreated(nativeSdkBridgeScript(), nullptr);
                            EventRegistrationToken bridge_token = {};
                            uint64_t bridge_window_id = found->second.window_id;
                            std::string bridge_label = found->second.label;
                            found->second.webview->add_WebMessageReceived(Callback<ICoreWebView2WebMessageReceivedEventHandler>(
                                [host, key, bridge_window_id, bridge_label, lifetime](ICoreWebView2 *, ICoreWebView2WebMessageReceivedEventArgs *args) -> HRESULT {
                                    auto token = lifetime.lock();
                                    if (!token) return S_OK;
                                    if (!token->alive || !args || !host->bridge_callback) return S_OK;
                                    WebViewCallbackScope scope(host);

                                    LPWSTR message_bytes = nullptr;
                                    if (FAILED(args->TryGetWebMessageAsString(&message_bytes)) || !message_bytes) return S_OK;
                                    std::wstring message_wide(message_bytes);
                                    CoTaskMemFree(message_bytes);
                                    std::string message = narrow(message_wide);

                                    std::string origin = "zero://inline";
                                    LPWSTR source_bytes = nullptr;
                                    if (SUCCEEDED(args->get_Source(&source_bytes)) && source_bytes) {
                                        std::wstring source_wide(source_bytes);
                                        CoTaskMemFree(source_bytes);
                                        std::string source_url = narrow(source_wide);
                                        auto source_webview = host->webviews.find(key);
                                        origin = source_webview == host->webviews.end()
                                            ? originForUrl(source_url)
                                            : bridgeOriginForWebViewUrl(source_webview->second, source_url);
                                    }

                                    DeferredWebViewEvent event;
                                    event.kind = DeferredWebViewEvent::Kind::Bridge;
                                    event.window_id = bridge_window_id;
                                    event.view_key = key;
                                    event.label = bridge_label;
                                    event.message = std::move(message);
                                    event.origin = std::move(origin);
                                    queueWebViewEvent(host, std::move(event));
                                    return S_OK;
                                }).Get(), &bridge_token);
                        }
                        EventRegistrationToken accelerator_token = {};
                        uint64_t accelerator_window_id = found->second.window_id;
                        found->second.controller->add_AcceleratorKeyPressed(Callback<ICoreWebView2AcceleratorKeyPressedEventHandler>(
                            [host, key, accelerator_window_id, lifetime](ICoreWebView2Controller *, ICoreWebView2AcceleratorKeyPressedEventArgs *args) -> HRESULT {
                                auto token = lifetime.lock();
                                if (!token) return S_OK;
                                if (!token->alive || !args) return S_OK;
                                WebViewCallbackScope scope(host);
                                COREWEBVIEW2_KEY_EVENT_KIND kind = COREWEBVIEW2_KEY_EVENT_KIND_KEY_DOWN;
                                if (FAILED(args->get_KeyEventKind(&kind))) return S_OK;
                                if (kind != COREWEBVIEW2_KEY_EVENT_KIND_KEY_DOWN && kind != COREWEBVIEW2_KEY_EVENT_KIND_SYSTEM_KEY_DOWN) return S_OK;
                                UINT virtual_key = 0;
                                if (FAILED(args->get_VirtualKey(&virtual_key))) return S_OK;
                                /* Handled is decided now, from the key state
                                 * of this keydown; the app hears it later. */
                                DeferredWebViewEvent event;
                                event.kind = DeferredWebViewEvent::Kind::Shortcut;
                                if (!matchShortcutForWindow(host, windowForId(host, accelerator_window_id), virtual_key, &event.shortcut)) {
                                    /* An app shortcut on the same keys wins.
                                     * With the browser keys on, WebView2
                                     * answers DevTools and zoom keys itself. */
                                    if (host->webview_browser_shortcuts) return S_OK;
                                    if (host->webview_inspection && isDevToolsShortcut(virtual_key, keyDown(VK_CONTROL), keyDown(VK_SHIFT), keyDown(VK_MENU))) {
                                        args->put_Handled(TRUE);
                                        auto inspected = host->webviews.find(key);
                                        if (kind == COREWEBVIEW2_KEY_EVENT_KIND_KEY_DOWN && inspected != host->webviews.end() && inspected->second.webview)
                                            inspected->second.webview->OpenDevToolsWindow();
                                        return S_OK;
                                    }
                                    const int zoom_step = host->webview_zoom ? zoomShortcut(virtual_key, keyDown(VK_CONTROL), keyDown(VK_MENU)) : kNoZoomShortcut;
                                    if (zoom_step != kNoZoomShortcut) {
                                        args->put_Handled(TRUE);
                                        auto zoomed = host->webviews.find(key);
                                        if (kind == COREWEBVIEW2_KEY_EVENT_KIND_KEY_DOWN && zoomed != host->webviews.end() && zoomed->second.controller) {
                                            double current = 1.0;
                                            zoomed->second.controller->get_ZoomFactor(&current);
                                            zoomed->second.controller->put_ZoomFactor(zoom_step == 0 ? zoomed->second.zoom : steppedZoomFactor(current, zoom_step));
                                        }
                                    }
                                    return S_OK;
                                }
                                args->put_Handled(TRUE);
                                event.window_id = accelerator_window_id;
                                queueWebViewEvent(host, std::move(event));
                                return S_OK;
                            }).Get(), &accelerator_token);

                        found->second.webview->AddWebResourceRequestedFilter(L"https://native-sdk-app.localhost/*", COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL);
                        EventRegistrationToken asset_token = {};
                        found->second.webview->add_WebResourceRequested(Callback<ICoreWebView2WebResourceRequestedEventHandler>(
                            [host, key, environment_ref, lifetime, generation](ICoreWebView2 *, ICoreWebView2WebResourceRequestedEventArgs *args) -> HRESULT {
                                auto token = lifetime.lock();
                                if (!token) return S_OK;
                                if (!token->alive || !args) return S_OK;
                                WebViewCallbackScope scope(host);
                                auto found = host->webviews.find(key);
                                if (found == host->webviews.end()) return S_OK;
                                ComPtr<ICoreWebView2WebResourceRequest> request;
                                if (FAILED(args->get_Request(&request)) || !request) return S_OK;
                                LPWSTR uri_bytes = nullptr;
                                if (FAILED(request->get_Uri(&uri_bytes)) || !uri_bytes) return S_OK;
                                std::wstring uri_wide(uri_bytes);
                                CoTaskMemFree(uri_bytes);
                                std::string uri = narrow(uri_wide);
                                if (const char *path = native_sdk_resource_path(host->resources, uri.c_str(), kAssetVirtualOrigin)) {
                                    if (found->second.engine_generation == generation)
                                        beginResource(host, found->second, path, environment_ref.Get(), args, request.Get());
                                    return S_OK;
                                }
                                if (!isInternalAssetUrl(found->second, uri)) return S_OK;
                                ComPtr<ICoreWebView2WebResourceResponse> response = assetWebResourceResponse(environment_ref.Get(), found->second, uri, request.Get());
                                if (response) args->put_Response(response.Get());
                                return S_OK;
                            }).Get(), &asset_token);

                        EventRegistrationToken token = {};
                        found->second.webview->add_NavigationStarting(Callback<ICoreWebView2NavigationStartingEventHandler>(
                            [host, key, lifetime, generation](ICoreWebView2 *, ICoreWebView2NavigationStartingEventArgs *args) -> HRESULT {
                                auto token = lifetime.lock();
                                if (!token) return S_OK;
                                if (!token->alive) return S_OK;
                                WebViewCallbackScope scope(host);
                                LPWSTR uri_bytes = nullptr;
                                if (!args || FAILED(args->get_Uri(&uri_bytes))) return S_OK;
                                std::wstring uri_wide = uri_bytes ? std::wstring(uri_bytes) : std::wstring();
                                if (uri_bytes) CoTaskMemFree(uri_bytes);
                                std::string uri = narrow(uri_wide);
                                auto found = host->webviews.find(key);
                                if (found == host->webviews.end() || found->second.engine_generation != generation) {
                                    args->put_Cancel(TRUE);
                                    return S_OK;
                                }
                                UINT64 id = 0;
                                args->get_NavigationId(&id);
                                auto &view = found->second;
                                if (webViewAllowsNavigation(host, view, uri)) {
                                    if (view.label != "main" && id) {
                                        ++view.title_request; // discard outstanding reads, even if the load is cancelled
                                        view.pending_navigation = view.loading_navigation = id;
                                        view.pending_url = uri;
                                        view.navigation_evidence.begin(uri_wide);
                                        view.interrupted = false;
                                        view.load_error = 0;
                                        view.failed_url.clear();
                                        reportNavigation(host, key, view);
                                    }
                                    cancelViewResources(host, found->second);
                                    return S_OK;
                                }
                                // A blocked redirect ends an already-started navigation.
                                if (id && id == view.pending_navigation) {
                                    view.interrupted = true;
                                    view.pending_navigation = view.loading_navigation = 0;
                                    reportNavigation(host, key, view);
                                }
                                if (host->external_link_action == 1 && externalListMatches(host->allowed_external_urls, uri)) {
                                    DeferredWebViewEvent event;
                                    event.kind = DeferredWebViewEvent::Kind::OpenExternal;
                                    event.url = uri_wide;
                                    queueWebViewEvent(host, std::move(event));
                                }
                                args->put_Cancel(TRUE);
                                return S_OK;
                            }).Get(), &token);
                        // SourceChanged also fires for provisional and error pages,
                        // and NavigationCompleted waits for every resource and fails
                        // for a site's own 404 page. ContentLoading marks the switch
                        // to the new page; the HistoryChanged after it has the flags.
                        // History API changes need no load.
                        if (found->second.label != "main") {
                            auto changed = [host, key, lifetime, generation](bool same_document) -> HRESULT {
                                auto alive = lifetime.lock();
                                if (!alive || !alive->alive) return S_OK;
                                WebViewCallbackScope scope(host);
                                auto view = host->webviews.find(key);
                                if (view != host->webviews.end() && view->second.engine_generation == generation) {
                                    if (same_document) view->second.same_document = true;
                                    reportNavigation(host, key, view->second, true);
                                }
                                return S_OK;
                            };
                            auto &engine = found->second.webview;
                            observeWebViewRequests(host, key, found->second);
                            engine->add_HistoryChanged(Callback<ICoreWebView2HistoryChangedEventHandler>(
                                [changed](ICoreWebView2 *, IUnknown *) -> HRESULT { return changed(false); }).Get(), &token);
                            engine->add_SourceChanged(Callback<ICoreWebView2SourceChangedEventHandler>(
                                [changed](ICoreWebView2 *, ICoreWebView2SourceChangedEventArgs *args) -> HRESULT {
                                    BOOL document = TRUE;
                                    if (args && SUCCEEDED(args->get_IsNewDocument(&document)) && !document)
                                        return changed(true);
                                    return S_OK;
                                }).Get(), &token);
                            engine->add_DocumentTitleChanged(Callback<ICoreWebView2DocumentTitleChangedEventHandler>(
                                [host, key, lifetime, generation](ICoreWebView2 *, IUnknown *) -> HRESULT {
                                    auto alive = lifetime.lock();
                                    if (!alive || !alive->alive) return S_OK;
                                    WebViewCallbackScope scope(host);
                                    auto view = host->webviews.find(key);
                                    if (view != host->webviews.end() && view->second.engine_generation == generation)
                                        readWebViewTitle(host, key, view->second);
                                    return S_OK;
                                }).Get(), &token);
                            engine->add_ContentLoading(Callback<ICoreWebView2ContentLoadingEventHandler>(
                                [host, key, lifetime, generation](ICoreWebView2 *, ICoreWebView2ContentLoadingEventArgs *args) -> HRESULT {
                                    auto alive = lifetime.lock();
                                    if (!alive || !alive->alive || !args) return S_OK;
                                    WebViewCallbackScope scope(host);
                                    auto view = host->webviews.find(key);
                                    UINT64 id = 0;
                                    BOOL error_page = TRUE;
                                    if (view == host->webviews.end() || view->second.engine_generation != generation ||
                                        FAILED(args->get_NavigationId(&id)) || id != view->second.pending_navigation ||
                                        FAILED(args->get_IsErrorPage(&error_page)) || error_page) return S_OK;
                                    view->second.pending_navigation = 0;
                                    view->second.committed = true;
                                    view->second.same_document = false;
                                    view->second.reported_title.clear();
                                    // Keep the commit even when Stop races HistoryChanged.
                                    // The following history notification supplies the new flags.
                                    view->second.reported_url = view->second.pending_url;
                                    readWebViewTitle(host, key, view->second);
                                    return S_OK;
                                }).Get(), &token);
                            engine->add_NavigationCompleted(Callback<ICoreWebView2NavigationCompletedEventHandler>(
                                [host, key, lifetime, generation](ICoreWebView2 *, ICoreWebView2NavigationCompletedEventArgs *args) -> HRESULT {
                                    auto alive = lifetime.lock();
                                    if (!alive || !alive->alive || !args) return S_OK;
                                    WebViewCallbackScope scope(host);
                                    auto view = host->webviews.find(key);
                                    UINT64 id = 0;
                                    if (view == host->webviews.end() || view->second.engine_generation != generation ||
                                        FAILED(args->get_NavigationId(&id))) return S_OK;
                                    auto &child = view->second;
                                    if (id != child.loading_navigation) return S_OK; // superseded
                                    completeWebViewNavigation(host, key, child, WebViewCompletion(args));
                                    return S_OK;
                                }).Get(), &token);
                        }
                        EventRegistrationToken new_window_token = {};
                        found->second.webview->add_NewWindowRequested(Callback<ICoreWebView2NewWindowRequestedEventHandler>(
                            [host, key, lifetime, generation](ICoreWebView2 *, ICoreWebView2NewWindowRequestedEventArgs *args) -> HRESULT {
                                if (!args) return S_OK;
                                /* Handled with no NewWindow set: WebView2 opens
                                 * no popup of its own and window.open returns
                                 * null. Set first, so a closing view opens none
                                 * either. */
                                args->put_Handled(TRUE);
                                auto token = lifetime.lock();
                                if (!token || !token->alive) return S_OK;
                                WebViewCallbackScope scope(host);
                                LPWSTR uri_bytes = nullptr;
                                if (FAILED(args->get_Uri(&uri_bytes))) return S_OK;
                                std::wstring uri_wide = uri_bytes ? std::wstring(uri_bytes) : std::wstring();
                                if (uri_bytes) CoTaskMemFree(uri_bytes);
                                auto found = host->webviews.find(key);
                                if (found == host->webviews.end() || found->second.engine_generation != generation) return S_OK;
                                const auto &view = found->second;
                                refuseNewWindow(host, &view, uri_wide);
                                const auto *policy = webViewPolicy(host, view.label);
                                BOOL user = FALSE;
                                const std::string url = narrow(uri_wide);
                                if (policy && SUCCEEDED(args->get_IsUserInitiated(&user)) && user &&
                                    native_sdk_webview_http_url(url.c_str()) && originForUrl(url) != kAssetVirtualOrigin &&
                                    childAllowsUrl(policy, url, &view)) {
                                    DeferredWebViewEvent event;
                                    event.kind = DeferredWebViewEvent::Kind::NewWindow;
                                    event.window_id = view.window_id;
                                    event.view_key = key;
                                    event.label = view.label;
                                    event.generation = generation;
                                    event.webview_url = url;
                                    queueWebViewEvent(host, std::move(event));
                                }
                                return S_OK;
                            }).Get(), &new_window_token);
                        if (!found->second.window_drag_regions) loadWebViewSource(found->second);
                    }
                    return S_OK;
                }).Get());
            if (FAILED(controller_request)) {
                failWindowDragInitialization(host, key, controller_request);
                failChildWebViewLaunch(host, key, controller_request);
            }
            return controller_request;
        }).Get());
    if (FAILED(hr)) {
        auto pending = host->webviews.find(key);
        if (pending != host->webviews.end()) pending->second.creating = false;
    }
    return hr;
}
#endif

/* This view's controller is closed: a browser exit closed it (WebView2
 * closes every control of the environment), or WebView2 closed it on its
 * own. The HWND and the declarations stay. Closing it first makes sure no
 * engine outlives the view's handle on it. */
static void loseChildWebViewEngine(Host *host, ChildWebView &webview) {
    cancelViewResources(host, webview);
#if NATIVE_SDK_HAS_WEBVIEW2
    if (webview.controller) webview.controller->Close();
    webview.request_sent.Reset();
    webview.response_received.Reset();
    webview.loading_failed.Reset();
    webview.navigation_evidence = {};
    webview.controller.Reset();
    webview.webview.Reset();
#endif
    webview.creating = false;
    webview.window_drag_script_ready = false;
    webview.browser_pid = 0;
}

/* Whether WebView2 has already raised an exit for this engine that waits in
 * the queue for delivery (deliverWebViewEvents takes one event at a time, so
 * this holds while an earlier event's app callback runs). */
static bool webViewExitQueued(const Host *host, const std::string &key, uint64_t generation) {
    for (const DeferredWebViewEvent &event : host->webview_events) {
        const bool exit = event.kind == DeferredWebViewEvent::Kind::ProcessGone || event.kind == DeferredWebViewEvent::Kind::BrowserReleased;
        if (exit && event.view_key == key && event.generation == generation) return true;
    }
    return false;
}

/* Start a replacement engine for a view whose engine is gone. After a
 * browser exit this waits until the old browser process has released the
 * user data folder; deliverWebViewEvent resumes it on BrowserReleased. The
 * new generation drops every later callback from the old engine. */
static void relaunchChildWebView(Host *host, const std::string &key) {
#if NATIVE_SDK_HAS_WEBVIEW2
    auto found = host->webviews.find(key);
    if (found == host->webviews.end() || !found->second.hwnd) return;
    ChildWebView &webview = found->second;
    if (webview.creating || webview.controller) return;
    if (!webview.browser_released) {
        webview.relaunch_requested = true;
        return;
    }
    webview.relaunch_requested = false;
    webview.relaunched = true;
    webview.environment.Reset();
    webview.engine_generation = host->next_engine_generation++;
    const HRESULT started = createChildWebView(host, key);
    if (FAILED(started)) failChildWebViewLaunch(host, key, started);
#else
    (void)host;
    (void)key;
#endif
}

/* Load the view's declared content, first starting a replacement engine
 * when the old one is gone. A view whose engine is still starting loads
 * its newest declarations when the controller arrives. */
static void loadOrRelaunchChildWebView(Host *host, const std::string &key) {
#if NATIVE_SDK_HAS_WEBVIEW2
    auto found = host->webviews.find(key);
    if (found == host->webviews.end()) return;
    ChildWebView &webview = found->second;
    if (webview.webview) {
        if (!webViewEngineClosed(loadWebViewSource(webview))) return;
        /* The controller is closed and its loss not yet reported. After a
         * browser exit, WebView2 has queued that report (ProcessFailed or
         * BrowserProcessExited), and it recovers the view once the old
         * browser has released the user data folder; leave it to that.
         * Otherwise WebView2 closed this controller while its browser goes
         * on serving other views, and no report ever comes, so the
         * replacement starts now and joins that browser. */
        if (webViewExitQueued(host, key, webview.engine_generation)) return;
        endViewDownloads(host, webview.window_id, webview.label, kWebViewDownloadFailed);
        loseChildWebViewEngine(host, webview);
        webview.browser_released = true;
        relaunchChildWebView(host, key);
    } else if (!webview.creating) {
        relaunchChildWebView(host, key);
    }
#else
    (void)host;
    (void)key;
#endif
}

static void applyChildWebViewLayer(Host *host, uint64_t window_id, const std::string &label) {
    if (!host) return;
    (void)label;
    reorderWindowChildren(host, window_id);
}

static Host *hostFromWindow(HWND hwnd) {
    return reinterpret_cast<Host *>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
}

/* App activation is the foreground belonging to this process, on any of
 * its threads. WM_ACTIVATEAPP alone cannot tell: Windows sends it per
 * thread, and the app's dialogs run on threads of their own. Opening one
 * deactivates the windows' thread while the app keeps the foreground, and
 * a switch between that dialog and another app never reaches this thread
 * at all. The foreground hook follows those switches. One host runs per
 * process; the hook's callback carries no context of its own. */
static Host *g_activation_host = nullptr;

static bool threadInThisProcess(DWORD thread_id) {
    if (thread_id == 0) return false;
    HANDLE thread = OpenThread(THREAD_QUERY_LIMITED_INFORMATION, FALSE, thread_id);
    if (!thread) return false;
    const DWORD process_id = GetProcessIdOfThread(thread);
    CloseHandle(thread);
    return process_id == GetCurrentProcessId();
}

/* Reports a change of app activation. The event names no window, so it
 * goes out through `preferred` when that is one of the app's windows,
 * else through the first open one. */
static void setAppActive(Host *host, bool active, HWND preferred) {
    if (!host || host->app_active == active) return;
    host->app_active = active;
    Window *target = nullptr;
    for (auto &entry : host->windows) {
        if (!entry.second.hwnd) continue;
        if (entry.second.hwnd == preferred) {
            target = &entry.second;
            break;
        }
        if (!target) target = &entry.second;
    }
    if (target) emit(host, *target, active ? kAppActivated : kAppDeactivated);
}

static void CALLBACK foregroundChanged(HWINEVENTHOOK, DWORD, HWND, LONG, LONG, DWORD, DWORD) {
    /* The current foreground, not the event's window: the hook reports
     * after the fact, and a later switch may already have happened. No
     * foreground at all is a moment between two windows, not a switch. */
    HWND foreground = GetForegroundWindow();
    if (!foreground) return;
    DWORD process_id = 0;
    GetWindowThreadProcessId(foreground, &process_id);
    setAppActive(g_activation_host, process_id == GetCurrentProcessId(), nullptr);
}

/* The user's app color preference: AppsUseLightTheme == 0 means dark.
 * Read through advapi32 dynamically (the credential store does the same)
 * so no extra import library is needed; a missing value (very old
 * builds) reads as light. */
static bool windowsAppsUseDarkTheme() {
    HMODULE advapi = LoadLibraryW(L"advapi32.dll");
    if (!advapi) return false;
    using RegGetValueWFn = LSTATUS(WINAPI *)(HKEY, LPCWSTR, LPCWSTR, DWORD, LPDWORD, PVOID, LPDWORD);
    auto reg_get_value = reinterpret_cast<RegGetValueWFn>(
        reinterpret_cast<void *>(GetProcAddress(advapi, "RegGetValueW")));
    bool dark = false;
    if (reg_get_value) {
        DWORD value = 1;
        DWORD size = sizeof(value);
        if (reg_get_value(HKEY_CURRENT_USER,
                          L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
                          L"AppsUseLightTheme", RRF_RT_REG_DWORD, nullptr, &value, &size) == ERROR_SUCCESS) {
            dark = value == 0;
        }
    }
    FreeLibrary(advapi);
    return dark;
}

static bool highContrastEnabled() {
    HIGHCONTRASTW contrast = {};
    contrast.cbSize = sizeof(contrast);
    return SystemParametersInfoW(SPI_GETHIGHCONTRAST, sizeof(contrast), &contrast, 0) &&
        (contrast.dwFlags & HCF_HIGHCONTRASTON) != 0;
}

/* Standard-chrome titlebars follow the OS app color scheme: the
 * immersive-dark attribute flips the DWM caption to its dark palette,
 * so an app rendering the dark theme (apps follow the OS scheme through
 * the appearance channel by default) does not sit under a glaring white
 * titlebar. Hidden-titlebar windows own their caption fidelity already
 * (syncHiddenCaptionColor samples the presented header pixels — a
 * strictly better signal), and chromeless windows have no caption at
 * all, so both stay out of this. Older builds reject the attribute and
 * keep the system default. */
static void applyStandardTitlebarColorScheme(Window &window) {
    if (!window.hwnd || windowUsesHiddenTitlebar(window) || windowIsChromeless(window)) return;
    const DwmApi &dwm = dwmApi();
    if (!dwm.set_window_attribute) return;
    const BOOL dark = windowsAppsUseDarkTheme() ? TRUE : FALSE;
    dwm.set_window_attribute(window.hwnd, kDwmwaUseImmersiveDarkMode, &dark, sizeof(dark));
}

/* Appearance from OS settings: the apps dark preference, disabled
 * client-area animations as the reduce-motion signal, and the high
 * contrast accessibility flag. Emitted once after START and again
 * whenever a settings broadcast changes any of the three values. */
static void emitAppearanceIfChanged(Host *host, bool force) {
    if (!host || !host->callback) return;
    const int dark = windowsAppsUseDarkTheme() ? 1 : 0;
    BOOL animations = TRUE;
    SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION, 0, &animations, 0);
    const int reduce_motion = animations ? 0 : 1;
    const int high_contrast = highContrastEnabled() ? 1 : 0;
    if (!force && dark == host->appearance_color_scheme && reduce_motion == host->appearance_reduce_motion && high_contrast == host->appearance_high_contrast) return;
    host->appearance_color_scheme = dark;
    host->appearance_reduce_motion = reduce_motion;
    host->appearance_high_contrast = high_contrast;
    /* Standard-chrome captions track the scheme live: flipping the OS
     * theme flips the titlebar with the appearance event the app
     * re-themes from. */
    for (auto &entry : host->windows) applyStandardTitlebarColorScheme(entry.second);
    WindowsEvent event = {};
    event.kind = kAppearance;
    event.color_scheme = dark;
    event.reduce_motion = reduce_motion;
    event.high_contrast = high_contrast;
    host->callback(host->callback_context, &event);
}

/* WM_TIMER for an id in the app-timer range: emit kTimer for the slot's
 * app timer id. A non-repeating timer frees its slot BEFORE emitting so
 * the handler may re-arm the same id (same contract as the AppKit and
 * GTK hosts). */
static bool handleAppTimerMessage(Host *host, WPARAM wparam) {
    if (!host || wparam < kAppTimerIdBase || wparam >= kAppTimerIdBase + kMaxAppTimers) return false;
    AppTimer &slot = host->app_timers[wparam - kAppTimerIdBase];
    if (!slot.in_use) return true;
    const uint64_t timer_id = slot.id;
    if (!slot.repeats) {
        if (slot.hwnd) KillTimer(slot.hwnd, wparam);
        slot.in_use = false;
        slot.hwnd = nullptr;
    }
    if (host->callback) {
        WindowsEvent event = {};
        event.kind = kTimer;
        event.timer_id = timer_id;
        event.timestamp_ns = gpuTimestampNs();
        host->callback(host->callback_context, &event);
    }
    return true;
}

/* Windows sizes only captioned windows to the work area when they
 * maximize; a caption-less popup covers the whole monitor, taskbar
 * included. Chromeless windows get the captioned behavior back: the
 * maximized frame is the work area of the window's monitor, grown by the
 * resize frame so the borders park offscreen and the client fills the
 * work area exactly, whether an app control, a drag-region double-click,
 * or the system menu maximized it. Writes that frame in screen
 * coordinates, plus the monitor rect it was taken from. */
static bool chromelessMaximizedFrame(HWND hwnd, HMONITOR monitor_handle, RECT *maximized, RECT *monitor_rect) {
    MONITORINFO monitor = {};
    monitor.cbSize = sizeof(monitor);
    if (!GetMonitorInfoW(monitor_handle, &monitor)) return false;
    RECT frame = {};
    const DWORD style = (DWORD)GetWindowLongPtrW(hwnd, GWL_STYLE);
    const DWORD ex_style = (DWORD)GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
    if (!adjustWindowRectForDpi(&frame, style, GetMenu(hwnd) != nullptr, ex_style, dpiForWindow(hwnd))) return false;
    maximized->left = monitor.rcWork.left + frame.left;
    maximized->top = monitor.rcWork.top + frame.top;
    maximized->right = monitor.rcWork.right + frame.right;
    maximized->bottom = monitor.rcWork.bottom + frame.bottom;
    if (monitor_rect) *monitor_rect = monitor.rcMonitor;
    return true;
}

static void applyChromelessMaximizedBounds(Host *host, HWND hwnd, MINMAXINFO *info) {
    if (!info || !chromelessWindowForHwnd(host, hwnd)) return;
    RECT maximized = {};
    RECT monitor = {};
    if (!chromelessMaximizedFrame(hwnd, MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &maximized, &monitor)) return;
    info->ptMaxPosition.x = maximized.left - monitor.left;
    info->ptMaxPosition.y = maximized.top - monitor.top;
    info->ptMaxSize.x = maximized.right - maximized.left;
    info->ptMaxSize.y = maximized.bottom - maximized.top;
}

/* WM_GETMINMAXINFO speaks in primary-monitor terms: when a window
 * maximizes onto another monitor, the system rescales those values by
 * the difference between the two monitors, which can overshoot a
 * monitor larger than the primary one. So the final frame of a maximized
 * chromeless window is set here, from the monitor it actually lands on,
 * whatever moved it: a maximize, or a maximized window moving to another
 * monitor. Pure z-order changes pass through. */
static void clampChromelessMaximizedFrame(Host *host, HWND hwnd, WINDOWPOS *pos) {
    if (!pos || ((pos->flags & SWP_NOMOVE) && (pos->flags & SWP_NOSIZE))) return;
    if (!IsZoomed(hwnd) || !chromelessWindowForHwnd(host, hwnd)) return;
    RECT proposed = {};
    GetWindowRect(hwnd, &proposed);
    if (!(pos->flags & SWP_NOMOVE)) OffsetRect(&proposed, pos->x - proposed.left, pos->y - proposed.top);
    if (!(pos->flags & SWP_NOSIZE)) {
        proposed.right = proposed.left + pos->cx;
        proposed.bottom = proposed.top + pos->cy;
    }
    RECT maximized = {};
    if (!chromelessMaximizedFrame(hwnd, MonitorFromRect(&proposed, MONITOR_DEFAULTTONEAREST), &maximized, nullptr)) return;
    pos->x = maximized.left;
    pos->y = maximized.top;
    pos->cx = maximized.right - maximized.left;
    pos->cy = maximized.bottom - maximized.top;
    pos->flags &= ~(SWP_NOMOVE | SWP_NOSIZE);
}

/* The loop window's procedure: everything marshalled onto the message
 * loop lands here rather than on an app window, which may close at any
 * time. Posted messages reach it from nested modal loops (dialogs, menus,
 * the move/size loop) too, because those dispatch every window message of
 * the thread; a thread message (PostThreadMessage) would be dropped by
 * them, and a waitable handle would not be serviced by them at all. */
static LRESULT CALLBACK loopWindowProc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam) {
    if (message == WM_NCCREATE) {
        auto *create = reinterpret_cast<CREATESTRUCTW *>(lparam);
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(create->lpCreateParams));
    }
    Host *host = hostFromWindow(hwnd);
    switch (message) {
        case kResourceReplyMessage:
            if (host && host->resources)
                host->resources->deliver(static_cast<uint32_t>(wparam) | (static_cast<uint64_t>(static_cast<uint32_t>(lparam)) << 32));
            return 0;
        case kWakeMessage:
            if (host && host->callback) {
                WindowsEvent wake = {};
                wake.kind = kWake;
                wake.window_id = 1;
                host->callback(host->callback_context, &wake);
            }
            return 0;
        case kRequestFrameMessage:
            if (host) {
                /* Cleared before emitting: a request made while this frame
                 * runs posts again instead of folding into a finished one. */
                host->frame_request_pending.store(false, std::memory_order_release);
                if (host->callback) {
                    WindowsEvent frame = {};
                    frame.kind = kFrame;
                    frame.window_id = 1;
                    host->callback(host->callback_context, &frame);
                }
            }
            return 0;
        case kAudioSessionMessage:
            if (host) audioHandleSessionMessage(host, wparam, lparam);
            return 0;
        case kToastActivationMessage: {
            auto *activation = reinterpret_cast<native_sdk_toast::Activation *>(lparam);
            if (activation) {
                deliverToastActivation(host, *activation);
                delete activation;
            }
            return 0;
        }
        case kAudioSpectrumMessage:
            if (host) audioHandleSpectrumMessage(host, wparam);
            return 0;
        case kDeliverWebViewEventsMessage:
            if (host) deliverWebViewEvents(host);
            return 0;
        case kDownloadPromptMessage:
            if (host) finishDownloadPrompts(host);
            return 0;
        case WM_TIMER:
            if (host && handleAppTimerMessage(host, wparam)) return 0;
            if (host && handleAudioTimerMessage(host, wparam)) return 0;
            return 0;
        default:
            break;
    }
    return DefWindowProcW(hwnd, message, wparam, lparam);
}

static HWND createLoopWindow(Host *host) {
    static bool registered = false;
    if (!registered) {
        WNDCLASSEXW wc = {};
        wc.cbSize = sizeof(wc);
        wc.lpfnWndProc = loopWindowProc;
        wc.hInstance = host->instance;
        wc.lpszClassName = L"NativeSdkLoopWindow";
        registered = RegisterClassExW(&wc) != 0;
    }
    return CreateWindowExW(0, L"NativeSdkLoopWindow", L"", 0, 0, 0, 0, 0, HWND_MESSAGE, nullptr, host->instance, host);
}

/* Explorer broadcasts this to every top-level window when it (re)creates
 * the taskbar, after a crash or restart, and on Windows 10 when the
 * primary display's DPI changes: icons added before are gone. */
static UINT taskbarCreatedMessage() {
    static const UINT message = RegisterWindowMessageW(L"TaskbarCreated");
    return message;
}

static LRESULT CALLBACK trayWindowProc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam) {
    if (message == WM_NCCREATE) {
        auto *create = reinterpret_cast<CREATESTRUCTW *>(lparam);
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(create->lpCreateParams));
    }
    Host *host = hostFromWindow(hwnd);
    if (message != 0 && message == taskbarCreatedMessage()) {
        if (host && host->tray_active) {
            /* Delete first, as Chromium does: after a DPI broadcast the
             * icon may still be there, and adding it again would fail. */
            NOTIFYICONDATAW data = notificationIconData(host);
            Shell_NotifyIconW(NIM_DELETE, &data);
            host->notification_icon_added = false;
            showNotificationIcon(host);
        }
        return 0;
    }
    if (message == kNotificationCallbackMessage) {
        if (!host || !host->tray_active) return 0;
        /* Version 4 callbacks: the event is LOWORD(lparam) and wparam is
         * the icon's anchor in screen coordinates. The shell sends the
         * raw mouse messages as well as NIN_SELECT (a click),
         * NIN_KEYSELECT (the keyboard selecting the focused icon) and
         * WM_CONTEXTMENU (a right click, Shift+F10 or the menu key);
         * reacting to both ran every click twice. Only the semantic ones
         * count, as in Chromium's status tray. */
        const UINT tray_event = LOWORD(lparam);
        const POINT anchor = { static_cast<short>(LOWORD(wparam)), static_cast<short>(HIWORD(wparam)) };
        if (tray_event == NIN_SELECT || tray_event == NIN_KEYSELECT) {
            if (keyDown(VK_MENU) && !host->tray_alternate_activation_command.empty()) {
                emitStatusCommand(host, host->tray_alternate_activation_command);
                return 0;
            }
            emitStatusCommand(host, host->tray_activation_command);
            showTrayMenu(host, hwnd, anchor);
            return 0;
        }
        if (tray_event == WM_CONTEXTMENU) showTrayMenu(host, hwnd, anchor);
        return 0;
    }
    /* Only the host destroys this window; a WM_CLOSE sent to the process's
     * top-level windows (a Restart Manager close goes to the app windows,
     * which end the session) must not take the icon's owner away. */
    if (message == WM_CLOSE) return 0;
    if (answerPopupMenuOwnerDraw(host, message, lparam)) return TRUE;
    return DefWindowProcW(hwnd, message, wparam, lparam);
}

/* The window that owns the notification icon, created with the first
 * tray and kept for the host's life. Chromium's status tray and Tauri's
 * tray-icon also give their icons a window of their own. The first app
 * window owned it before, so closing that window orphaned the icon. It is
 * a hidden top-level popup because message-only windows miss the
 * TaskbarCreated broadcast; WS_EX_TOOLWINDOW keeps it off the taskbar and
 * Alt+Tab. */
static HWND ensureTrayWindow(Host *host) {
    if (!host) return nullptr;
    if (host->tray_window) return host->tray_window;
    static bool registered = false;
    if (!registered) {
        WNDCLASSEXW wc = {};
        wc.cbSize = sizeof(wc);
        wc.lpfnWndProc = trayWindowProc;
        wc.hInstance = host->instance;
        wc.lpszClassName = L"NativeSdkTrayWindow";
        registered = RegisterClassExW(&wc) != 0;
    }
    HWND hwnd = CreateWindowExW(WS_EX_TOOLWINDOW, L"NativeSdkTrayWindow", L"", WS_POPUP, 0, 0, 0, 0, nullptr, nullptr, host->instance, host);
    if (!hwnd) return nullptr;
    /* An elevated app still hears the broadcast from the unelevated shell. */
    ChangeWindowMessageFilterEx(hwnd, taskbarCreatedMessage(), MSGFLT_ALLOW, nullptr);
    host->tray_window = hwnd;
    return hwnd;
}

/* Deliver the app's shutdown at most once: the run loop's exit (a
 * last-window close, quitApp) and a session end (endSession) both lead
 * here, and the runtime's stop hook must run exactly once. */
static void deliverShutdown(Host *host) {
    if (host->shutdown_delivered || !host->callback) return;
    host->shutdown_delivered = true;
    WindowsEvent shutdown = {};
    shutdown.kind = kShutdown;
    shutdown.window_id = 1;
    host->callback(host->callback_context, &shutdown);
}

/* Cancel a dialog the app's windows own, directly or through another
 * dialog (the overwrite prompt a save dialog raises): its modal loop
 * holds the dispatch that opened it. The enumeration runs top of the
 * z-order first, so an inner dialog closes before its owner. */
static BOOL CALLBACK closeOwnedDialog(HWND hwnd, LPARAM lparam) {
    Host *host = reinterpret_cast<Host *>(lparam);
    if (!IsWindowVisible(hwnd) || windowForHwnd(host, hwnd)) return TRUE;
    for (HWND owner = GetWindow(hwnd, GW_OWNER); owner; owner = GetWindow(owner, GW_OWNER)) {
        if (!windowForHwnd(host, owner)) continue;
        PostMessageW(hwnd, WM_CLOSE, 0, 0);
        break;
    }
    return TRUE;
}

/* A confirmed session end (WM_ENDSESSION, wParam TRUE): logoff, system
 * shutdown or restart, or a Restart Manager close (ENDSESSION_CLOSEAPP)
 * from an installer that needs the app's files. It is not the user's
 * close, so close_policy does not apply: a window hidden behind the
 * tray gets the message like a visible one.
 *
 * Every top-level window receives the message, so only the first acts,
 * and a quit whose shutdown already ran finishes its own teardown.
 *
 * Outside any runtime dispatch (the common case) it delivers the same
 * shutdown event a quit does, synchronously: at logoff or shutdown
 * Windows may end the process any time after the message returns, so
 * the stop hook, and the persistence flush and journal seal that run in
 * the shutdown dispatch, finish first. The process then ends here
 * instead of returning to the loop. Restart Manager waits for it to
 * exit and sends WM_CLOSE as soon as this returns, and Windows considers
 * a process that hides or destroys its windows ready to be killed, so
 * the regular teardown would stop at an arbitrary point anyway.
 * Chromium (SessionEnding), Electron, and tao end the process the same
 * way. The tray icon goes first: the shell keeps a dead process's icon
 * until the pointer crosses it, and after a Restart Manager close the
 * session goes on.
 *
 * Inside a runtime dispatch (a dialog the app opened is in its modal
 * loop) the runtime queues the shutdown until that dispatch commits, to
 * keep events in causal order, so ending the process here would lose
 * the stop hook. The host lets the dispatch unwind instead: it cancels
 * the dialogs the app's windows own, ignores further closes, and
 * returns. The dispatch finishes, the queued shutdown runs the stop
 * hook, and the loop exits into the regular teardown. A Restart Manager
 * close waits for that; at logoff or shutdown it races the session
 * ending after this returns. */
static void endSession(Host *host) {
    if (host->shutdown_delivered) return;
    if (host->runtime_dispatch_depth == 0) {
        deliverShutdown(host);
        removeNotificationIcon(host);
        TerminateProcess(GetCurrentProcess(), 0);
        return;
    }
    host->session_ending = true;
    deliverShutdown(host);
    host->running = false;
    EnumThreadWindows(GetCurrentThreadId(), closeOwnedDialog, reinterpret_cast<LPARAM>(host));
}

/* ------------------------------------------------------------------------
 * Window placement.
 *
 * The placement cache answers window_placement_fn (WindowPlacementCache
 * has its units). It advances only at settle points: the end of an
 * interactive move or size (WM_EXITSIZEMOVE), any other window-position
 * change outside that loop (WM_WINDOWPOSCHANGED: programmatic moves,
 * Win+arrow, maximize, restore even when it keeps the rect, DPI changes),
 * creation, and just before WM_DESTROY
 * clears the hwnd. Inside the interactive loop it keeps the pre-drag
 * answer, so a drag's frame events leave the persisted record alone and
 * the drag is written once, when it ends. */

static Window *windowEntryForHwnd(Host *host, HWND hwnd) {
    if (!host || !hwnd) return nullptr;
    for (auto &entry : host->windows) {
        if (entry.second.hwnd == hwnd) return &entry.second;
    }
    return nullptr;
}

static bool monitorWorkArea(HMONITOR monitor, RECT *work) {
    MONITORINFO info = {};
    info.cbSize = sizeof(info);
    if (!monitor || !GetMonitorInfoW(monitor, &info)) return false;
    *work = info.rcWork;
    return true;
}

/* GetWindowPlacement reports rcNormalPosition in WORKSPACE coordinates
 * for ordinary top-level windows: relative to the work area of the
 * monitor the rect is on, so a taskbar docked at the top or left of that
 * monitor offsets them from screen coordinates by its thickness (tool
 * windows get screen coordinates). The offset belongs to the monitor of
 * the SCREEN rect, which the workspace rect can miss by up to that
 * thickness near a monitor edge, so a result that lands on another
 * monitor is converted once more with that monitor's offset. */
static RECT screenRectFromWorkspace(HWND hwnd, const RECT &workspace) {
    if ((GetWindowLongPtrW(hwnd, GWL_EXSTYLE) & WS_EX_TOOLWINDOW) != 0) return workspace;
    RECT screen = workspace;
    HMONITOR monitor = MonitorFromRect(&workspace, MONITOR_DEFAULTTOPRIMARY);
    for (int pass = 0; pass < 2; ++pass) {
        MONITORINFO info = {};
        info.cbSize = sizeof(info);
        if (!monitor || !GetMonitorInfoW(monitor, &info)) break;
        screen = workspace;
        OffsetRect(&screen, info.rcWork.left - info.rcMonitor.left, info.rcWork.top - info.rcMonitor.top);
        HMONITOR landing = MonitorFromRect(&screen, MONITOR_DEFAULTTOPRIMARY);
        if (landing == monitor) break;
        monitor = landing;
    }
    return screen;
}

/* The placement for a NORMAL-state outer rect at `dpi`: the exact
 * inverse of outerRectAtContentOrigin. Invalid when the rect leaves no
 * content (nothing worth persisting). */
static WindowPlacementCache placementFromOuterRect(const Window &window, const RECT &outer, bool has_menu, UINT dpi, bool maximized) {
    const RECT insets = normalFrameInsets(window, window.frame_style, window.frame_ex_style, has_menu, dpi);
    const LONG content_width = outer.right - outer.left - insets.left - insets.right;
    const LONG content_height = outer.bottom - outer.top - insets.top - insets.bottom;
    WindowPlacementCache placement;
    if (content_width <= 0 || content_height <= 0) return placement;
    const double scale = (double)dpi / 96.0;
    placement.valid = true;
    placement.x = (double)(outer.left + insets.left);
    placement.y = (double)(outer.top + insets.top);
    placement.width = (double)content_width / scale;
    placement.height = (double)content_height / scale;
    placement.maximized = maximized;
    return placement;
}

/* A settle point: read the window's placement from Win32 and replace the
 * cache. Returns whether the cached answer changed.
 *  - Normal: the live window rect. A window snapped to a screen edge is
 *    normal too, so its snapped rect is what reopens (as a normal window);
 *    rcNormalPosition would hold the rect from before the snap, the frame
 *    Chromium and VS Code also decline to restore.
 *  - Maximized: rcNormalPosition, the frame Restore returns to, read at
 *    the DPI of the monitor it lies on.
 *  - Minimized: the frame settled before the minimize, with the mode a
 *    restore returns to (WPF_RESTORETOMAXIMIZED keeps
 *    minimized-from-maximized maximized).
 * A failed GetWindowPlacement keeps the last settled answer. `has_menu`
 * says whether the frame carries a menu bar strip; only creation passes
 * it explicitly, before the menu bar it sized the window for is
 * attached. */
static bool settleWindowPlacement(Window &window, bool has_menu) {
    if (!window.hwnd) return false;
    WINDOWPLACEMENT native = {};
    native.length = sizeof(native);
    if (!GetWindowPlacement(window.hwnd, &native)) return false;
    const bool iconic = IsIconic(window.hwnd) != FALSE;
    const bool zoomed = IsZoomed(window.hwnd) != FALSE;
    const bool maximized = zoomed || (iconic && (native.flags & WPF_RESTORETOMAXIMIZED) != 0);
    WindowPlacementCache next;
    if (iconic && window.placement.valid) {
        next = window.placement;
        next.maximized = maximized;
    } else if (iconic || zoomed) {
        const RECT outer = screenRectFromWorkspace(window.hwnd, native.rcNormalPosition);
        next = placementFromOuterRect(window, outer, has_menu, dpiForMonitor(MonitorFromRect(&outer, MONITOR_DEFAULTTONEAREST)), maximized);
    } else {
        RECT outer = {};
        if (!GetWindowRect(window.hwnd, &outer)) return false;
        next = placementFromOuterRect(window, outer, has_menu, dpiForWindow(window.hwnd), false);
    }
    if (!next.valid) return false;
    const WindowPlacementCache &current = window.placement;
    if (current.valid && current.x == next.x && current.y == next.y && current.width == next.width &&
        current.height == next.height && current.maximized == next.maximized) {
        return false;
    }
    window.placement = next;
    return true;
}

static bool settleWindowPlacement(Window &window) {
    return window.hwnd && settleWindowPlacement(window, GetMenu(window.hwnd) != nullptr);
}

/* A requested origin as a whole screen pixel. A restored origin is
 * whatever the state file holds, so a value far outside any virtual
 * screen is clamped first: rounding or offsetting it would overflow. The
 * placement policy then moves such a window onto a monitor. */
static LONG screenCoordinate(double value) {
    constexpr double kLimit = (double)(1 << 24);
    if (!std::isfinite(value)) return 0;
    if (value > kLimit) value = kLimit;
    if (value < -kLimit) value = -kLimit;
    return (LONG)std::lround(value);
}

/* The outer rect that puts the window's requested content size (logical
 * points, window.width/height) at a content origin in physical screen
 * pixels, at `dpi`. */
static RECT outerRectAtContentOrigin(const Window &window, bool has_menu, LONG content_x, LONG content_y, UINT dpi) {
    const double scale = (double)dpi / 96.0;
    const RECT insets = normalFrameInsets(window, window.frame_style, window.frame_ex_style, has_menu, dpi);
    RECT outer = {};
    outer.left = content_x - insets.left;
    outer.top = content_y - insets.top;
    outer.right = content_x + physicalContentExtent(window.width * scale) + insets.right;
    outer.bottom = content_y + physicalContentExtent(window.height * scale) + insets.bottom;
    return outer;
}

/* Move (never resize) a rect so it lies inside `area`; a rect larger
 * than the area keeps its top-left corner inside. */
static void moveRectInto(RECT *rect, const RECT &area) {
    const LONG width = rect->right - rect->left;
    const LONG height = rect->bottom - rect->top;
    LONG left = rect->left;
    LONG top = rect->top;
    if (left + width > area.right) left = area.right - width;
    if (top + height > area.bottom) top = area.bottom - height;
    if (left < area.left) left = area.left;
    if (top < area.top) top = area.top;
    OffsetRect(rect, left - rect->left, top - rect->top);
}

/* clamp_to_visible_screen leaves a frame where it was put while the
 * user can still grab it: the window's top strip (where its caption or
 * the app's own header is, kMinVisibleExtent / 2 logical px tall) must
 * lie within one monitor's work area vertically — its top edge not above
 * it — with at least kMinVisibleExtent logical px of its width inside it
 * (all of it, for a narrower window). Anything less — a monitor that is
 * gone, a smaller resolution, a hand-edited origin, or a record from
 * before origins were saved, whose (0, 0) content origin puts a standard
 * caption above the screen — moves the window onto the nearest monitor. */
constexpr int kMinVisibleExtent = 64;

static bool outerRectReachable(const RECT &outer, UINT dpi) {
    const LONG extent = MulDiv(kMinVisibleExtent, (int)dpi, 96);
    const LONG width = outer.right - outer.left;
    const LONG height = outer.bottom - outer.top;
    RECT strip = outer;
    strip.bottom = outer.top + std::min(height, extent / 2);
    RECT work = {};
    if (!monitorWorkArea(MonitorFromRect(&strip, MONITOR_DEFAULTTONULL), &work)) return false;
    if (strip.top < work.top || strip.bottom > work.bottom) return false;
    RECT visible = {};
    if (!IntersectRect(&visible, &strip, &work)) return false;
    return visible.right - visible.left >= std::min(width, extent);
}

/* Where a restored or explicit window opens: the outer rect for
 * CreateWindowEx, sized at the DPI of the monitor it lands on (a per-
 * monitor-aware window is created at that monitor's DPI), which is
 * returned through `dpi_out`. The origin is the requested content
 * origin, under the restore policy:
 *  - center_on_primary (restored frames): the saved size, centered on
 *    the primary monitor's work area; the saved origin is dropped.
 *  - clamp_to_visible_screen (restored frames, and every explicit
 *    origin): the origin as requested while the window stays reachable
 *    (outerRectReachable), else moved into the work area of the nearest
 *    monitor. */
static RECT positionedOuterRect(const Window &window, bool has_menu, UINT *dpi_out) {
    if (window.initial_placement == kInitialPlacementRestored && window.restore_policy == kRestorePolicyCenterOnPrimary) {
        const POINT zero = { 0, 0 };
        HMONITOR primary = MonitorFromPoint(zero, MONITOR_DEFAULTTOPRIMARY);
        const UINT dpi = dpiForMonitor(primary);
        RECT outer = outerRectAtContentOrigin(window, has_menu, 0, 0, dpi);
        RECT work = {};
        if (monitorWorkArea(primary, &work)) {
            const LONG width = outer.right - outer.left;
            const LONG height = outer.bottom - outer.top;
            OffsetRect(&outer, work.left + (work.right - work.left - width) / 2 - outer.left, work.top + (work.bottom - work.top - height) / 2 - outer.top);
            moveRectInto(&outer, work);
        }
        *dpi_out = dpi;
        return outer;
    }
    const LONG x = screenCoordinate(window.x);
    const LONG y = screenCoordinate(window.y);
    const POINT origin = { x, y };
    UINT dpi = dpiForMonitor(MonitorFromPoint(origin, MONITOR_DEFAULTTONEAREST));
    RECT outer = outerRectAtContentOrigin(window, has_menu, x, y, dpi);
    const UINT landing_dpi = dpiForMonitor(MonitorFromRect(&outer, MONITOR_DEFAULTTONEAREST));
    if (landing_dpi != dpi) {
        dpi = landing_dpi;
        outer = outerRectAtContentOrigin(window, has_menu, x, y, dpi);
    }
    if (!outerRectReachable(outer, dpi)) {
        HMONITOR nearest = MonitorFromRect(&outer, MONITOR_DEFAULTTONEAREST);
        const UINT nearest_dpi = dpiForMonitor(nearest);
        if (nearest_dpi != dpi) {
            dpi = nearest_dpi;
            outer = outerRectAtContentOrigin(window, has_menu, x, y, dpi);
        }
        RECT work = {};
        if (monitorWorkArea(nearest, &work)) moveRectInto(&outer, work);
    }
    *dpi_out = dpi;
    return outer;
}

static LRESULT CALLBACK windowProc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam) {
    if (message == WM_NCCREATE) {
        auto *create = reinterpret_cast<CREATESTRUCTW *>(lparam);
        auto *host = reinterpret_cast<Host *>(create->lpCreateParams);
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(host));
    }
    Host *host = hostFromWindow(hwnd);
    const Window *input_window = windowForHwnd(host, hwnd);
    if (input_window && input_window->click_through && message == WM_NCHITTEST) return HTTRANSPARENT;
    /* Hidden-titlebar (custom frame) windows first: DwmDefWindowProc
     * gets FIRST CLAIM on every message — it owns the DWM-drawn caption
     * buttons over the extended frame (hit-test, hover wash, press), and
     * the HTMAXBUTTON it answers is what makes Windows 11 pop snap
     * layouts on maximize-hover. Only when it declines does the message
     * reach the handlers below. */
    Window *chrome_window = hiddenTitlebarWindowForHwnd(host, hwnd);
    if (chrome_window) {
        const DwmApi &dwm = dwmApi();
        LRESULT dwm_result = 0;
        if (dwm.def_window_proc && dwm.def_window_proc(hwnd, message, wparam, lparam, &dwm_result)) return dwm_result;
        switch (message) {
            case WM_NCCALCSIZE:
                if (wparam) {
                    /* Reclaim ONLY the caption band: let DefWindowProc
                     * lay out the standard non-client frame, then pull
                     * the client's top edge back up so the caption band
                     * belongs to the app while the left/right/bottom
                     * resize borders keep their exact system metrics.
                     *
                     * The maximize pitfall: a maximized window's outer
                     * rect extends one frame thickness PAST the monitor
                     * on every side (the borders park offscreen). A
                     * client top restored to the outer top would put the
                     * first rows of content offscreen — clipped header,
                     * unreachable buttons — so when maximized the top is
                     * inset by the frame thickness at the window's CURRENT
                     * dpi (per-monitor correct on mixed-dpi setups). An
                     * attached menu bar keeps its strip: it lives in the
                     * band DefWindowProc reserved below the caption. */
                    NCCALCSIZE_PARAMS *params = reinterpret_cast<NCCALCSIZE_PARAMS *>(lparam);
                    const LONG original_top = params->rgrc[0].top;
                    const LRESULT def_result = DefWindowProcW(hwnd, WM_NCCALCSIZE, wparam, lparam);
                    if (def_result != 0) return def_result;
                    LONG top = original_top;
                    if (IsZoomed(hwnd)) top += hiddenFrameTopThickness(hwnd);
                    if (GetMenu(hwnd)) top += systemMetricForDpi(SM_CYMENU, dpiForWindow(hwnd));
                    params->rgrc[0].top = top;
                    return 0;
                }
                break;
            case WM_NCHITTEST: {
                /* DwmDefWindowProc above already claimed the caption
                 * buttons when the DWM draws them. DefWindowProc still
                 * owns the three REAL borders kept in WM_NCCALCSIZE
                 * (left/right/bottom and their corners) — trust any
                 * non-client answer it gives. */
                const LRESULT def_hit = DefWindowProcW(hwnd, WM_NCHITTEST, wparam, lparam);
                if (def_hit != HTCLIENT) return def_hit;
                POINT point = { (int)(short)LOWORD(lparam), (int)(short)HIWORD(lparam) };
                ScreenToClient(hwnd, &point);
                /* Top resize band: the caption removal moved the top
                 * frame INSIDE the client area, so hand its band back to
                 * the system. */
                const LRESULT band_hit = topResizeBandHit(*chrome_window, point);
                if (band_hit != HTNOWHERE) return band_hit;
                /* Caption buttons when DwmDefWindowProc stayed silent
                 * (composition off, older cores): DefWindowProc still
                 * performs minimize/maximize/close for these hit codes,
                 * so the cluster keeps working even without DWM visuals.
                 * The cluster rect comes from the same DefWindowProc
                 * layout the DWM draws from, split left-to-right into
                 * min | max | close. */
                RECT cluster = {};
                if (captionButtonsClientRect(hwnd, &cluster) && PtInRect(&cluster, point)) {
                    const LONG third = (cluster.right - cluster.left) / 3;
                    if (point.x < cluster.left + third) return HTMINBUTTON;
                    if (point.x < cluster.left + 2 * third) return HTMAXBUTTON;
                    return HTCLOSE;
                }
                /* The markup's window-drag regions ARE the caption:
                 * HTCAPTION buys the system move loop, double-click
                 * maximize toggle, and the right-click system menu with
                 * zero custom gesture code. */
                if (windowDragRegionHit(host, *chrome_window, point)) return HTCAPTION;
                return HTCLIENT;
            }
            case WM_ACTIVATE:
                /* Composition restarts (session reconnect, driver reset)
                 * drop frame extensions; the DWM custom-frame pattern
                 * re-extends on activation. Falls through to
                 * DefWindowProc below. */
                applyHiddenTitlebarFrame(*chrome_window);
                break;
            default:
                break;
        }
    }
    /* Chromeless windows hand the top frame to the client (see
     * windowReclaimsTopFrame) while restored. A maximized window keeps
     * DefWindowProc's inset: its frame parks the borders offscreen around
     * the work area, and the inset is what lands the client exactly on
     * it. */
    if (message == WM_NCCALCSIZE && wparam) {
        Window *chromeless_window = chromelessWindowForHwnd(host, hwnd);
        if (chromeless_window && windowReclaimsTopFrame(*chromeless_window) && !IsZoomed(hwnd)) {
            NCCALCSIZE_PARAMS *params = reinterpret_cast<NCCALCSIZE_PARAMS *>(lparam);
            const LONG original_top = params->rgrc[0].top;
            const LRESULT def_result = DefWindowProcW(hwnd, WM_NCCALCSIZE, wparam, lparam);
            if (def_result != 0) return def_result;
            params->rgrc[0].top = original_top;
            return 0;
        }
    }
    /* Chromeless windows (WS_POPUP, no caption): DefWindowProc owns the
     * resize frame when one exists; the app's window-drag regions are
     * the only caption there is, so a client-area hit inside one
     * answers HTCAPTION — the system move loop and the right-click
     * system menu for free, exactly like the hidden-titlebar shape. */
    if (message == WM_NCHITTEST) {
        Window *chromeless_window = chromelessWindowForHwnd(host, hwnd);
        if (chromeless_window) {
            const LRESULT def_hit = DefWindowProcW(hwnd, WM_NCHITTEST, wparam, lparam);
            if (def_hit != HTCLIENT) return def_hit;
            POINT point = { (int)(short)LOWORD(lparam), (int)(short)HIWORD(lparam) };
            ScreenToClient(hwnd, &point);
            const LRESULT band_hit = topResizeBandHit(*chromeless_window, point);
            if (band_hit != HTNOWHERE) return band_hit;
            if (windowDragRegionHit(host, *chromeless_window, point)) return HTCAPTION;
            return HTCLIENT;
        }
    }
    switch (message) {
        case kShowContextMenuMessage:
            if (host) showAppContextMenu(host, hwnd);
            return 0;
        case WM_MEASUREITEM:
        case WM_DRAWITEM:
            if (answerPopupMenuOwnerDraw(host, message, lparam)) return TRUE;
            break;
        case WM_KEYDOWN:
        case WM_SYSKEYDOWN:
            if (host && emitShortcutForHwnd(host, hwnd, wparam)) return 0;
            break;
        case WM_COMMAND:
            if (host) {
                if (lparam != 0 && emitNativeCommandForHwnd(host, reinterpret_cast<HWND>(lparam), HIWORD(wparam))) return 0;
                if (lparam == 0 && emitMenuCommandForId(host, hwnd, LOWORD(wparam))) return 0;
            }
            break;
        case WM_NOTIFY:
            if (host && lparam != 0) {
                NMHDR *header = reinterpret_cast<NMHDR *>(lparam);
                if (header && emitNativeCommandForHwnd(host, header->hwndFrom, header->code)) return 0;
            }
            break;
        case WM_ACTIVATEAPP:
            /* lParam names the thread being activated; one of this
             * process's own (a dialog's) keeps the app active. */
            if (host) setAppActive(host, wparam != FALSE || threadInThisProcess(static_cast<DWORD>(lparam)), hwnd);
            break;
        case WM_DROPFILES:
            if (host) {
                HDROP drop = reinterpret_cast<HDROP>(wparam);
                std::string paths = droppedFilePaths(drop);
                DragFinish(drop);
                if (!paths.empty()) {
                    for (auto &entry : host->windows) {
                        if (entry.second.hwnd == hwnd) {
                            emitFileDrop(host, entry.second, paths);
                            break;
                        }
                    }
                }
            }
            return 0;
        case WM_SIZE:
            if (host) {
                for (auto &entry : host->windows) {
                    if (entry.second.hwnd == hwnd) {
#if NATIVE_SDK_HAS_WEBVIEW2
                        auto main = host->webviews.find(webViewKey(entry.first, "main"));
                        if (main != host->webviews.end() && !main->second.frame_explicit) {
                            RECT rect = {};
                            GetClientRect(hwnd, &rect);
                            main->second.x = 0;
                            main->second.y = 0;
                            main->second.width = rect.right > rect.left ? (double)(rect.right - rect.left) : entry.second.width;
                            main->second.height = rect.bottom > rect.top ? (double)(rect.bottom - rect.top) : entry.second.height;
                            applyWebViewFrame(main->second);
                        }
#endif
                        /* Size, maximize/restore, minimize, and dpi changes
                         * all land here. */
                        syncTopResizeStrip(host, entry.first);
                        emit(host, entry.second, kResize);
                    }
                }
                /* Restore from minimize returns full cadence without
                 * dropping a beat: a heartbeat-paced emission may be
                 * parked up to a second out on a child surface's
                 * one-shot timer. SetTimer with the same id REPLACES the
                 * pending timer, so re-arming at the frame-grid delay
                 * (the last emit is at least a heartbeat old, so that
                 * delay computes to zero) is a clean supersede. */
                if (wparam != SIZE_MINIMIZED) {
                    for (auto &view_entry : host->native_views) {
                        NativeView &surface = view_entry.second;
                        if (surface.kind != kViewGpuSurface || !surface.hwnd || !surface.gpu_emission_scheduled) continue;
                        if (GetAncestor(surface.hwnd, GA_ROOT) != hwnd) continue;
                        surface.gpu_emission_scheduled = false;
                        gpuSurfaceScheduleFrameEmission(host, surface);
                    }
                }
            }
            emitMaximizedTransition(host, hwnd);
            return 0;
        case WM_SETFOCUS:
        case WM_KILLFOCUS:
            if (host) {
                /* Native child views own Win32 focus directly. Project
                 * their focus edges onto the owning top-level window so
                 * runtime key-window state follows child-to-child and
                 * cross-window focus moves, not only the rare edges
                 * delivered to the top-level HWND itself. */
                HWND root = GetAncestor(hwnd, GA_ROOT);
                for (auto &entry : host->windows) {
                    if (entry.second.hwnd == root) emit(host, entry.second, kWindowFrame);
                }
            }
            return 0;
        case WM_MOVE:
            if (host) {
                for (auto &entry : host->windows) {
                    if (entry.second.hwnd == hwnd) emit(host, entry.second, kWindowFrame);
                }
            }
            return 0;
        case WM_ENTERSIZEMOVE:
            if (Window *window = windowEntryForHwnd(host, hwnd)) window->in_size_move = true;
            break;
        case WM_EXITSIZEMOVE:
            /* The interactive move or size ended: the one settle point
             * for everything the loop did (a drag-to-top maximize
             * included). */
            if (Window *window = windowEntryForHwnd(host, hwnd)) {
                window->in_size_move = false;
                if (settleWindowPlacement(*window)) emit(host, *window, kWindowFrame);
            }
            break;
        case WM_WINDOWPOSCHANGED: {
            /* Every other change settles here: programmatic moves,
             * Win+arrow, maximize and restore, a DPI change's suggested
             * rect, a menu bar attached later. Not only frame changes: a
             * Restore of a maximized window that already sits at its
             * normal rect changes the mode and nothing else. The settle
             * compares against the cache, so a z-order or show change
             * costs a GetWindowPlacement and emits nothing. Settling
             * BEFORE DefWindowProc dispatches WM_MOVE and WM_SIZE lets the
             * frame events those send carry the new placement; a change
             * that sent no frame event (a resize that neither moves nor
             * changes the maximized state, or a mode change that keeps
             * the rect) gets one here. */
            Window *window = windowEntryForHwnd(host, hwnd);
            if (!window || window->in_size_move || !settleWindowPlacement(*window)) break;
            const uint64_t window_id = window->id;
            const uint64_t frame_events = window->frame_events;
            DefWindowProcW(hwnd, message, wparam, lparam);
            auto settled = host->windows.find(window_id);
            if (settled != host->windows.end() && settled->second.hwnd == hwnd && settled->second.frame_events == frame_events) {
                /* No WM_SIZE reported this one, so record the maximized
                 * state the event carries as reported. */
                settled->second.maximized = IsZoomed(hwnd) != FALSE;
                emit(host, settled->second, kWindowFrame);
            }
            return 0;
        }
        case WM_DPICHANGED:
            /* The window moved to a monitor with a different DPI (or the
             * user changed display scaling). Adopt the system-suggested
             * frame — it keeps the window the same LOGICAL size on the
             * new scale — then re-derive everything DPI-dependent: the
             * window's icons (sized per DPI), the hidden-titlebar band
             * (its caption metrics scale with the monitor), each native
             * child's physical frame, every gpu surface's
             * logical-size/scale pairing so the runtime re-rasterizes at
             * the new density, and each explicit child webview's
             * physical frame. The SetWindowPos WM_SIZE
             * re-emits kResize, which now carries the new scale. Only
             * per-monitor-DPI-aware processes receive this message. */
            if (host) {
                const RECT *suggested = reinterpret_cast<const RECT *>(lparam);
                if (suggested) {
                    SetWindowPos(hwnd, nullptr, suggested->left, suggested->top, suggested->right - suggested->left, suggested->bottom - suggested->top, SWP_NOZORDER | SWP_NOACTIVATE);
                }
                applyWindowIcon(host, hwnd);
                for (auto &entry : host->windows) {
                    if (entry.second.hwnd == hwnd && windowUsesHiddenTitlebar(entry.second)) applyHiddenTitlebarFrame(entry.second);
                }
                for (auto &view_entry : host->native_views) {
                    NativeView &view = view_entry.second;
                    if (!view.hwnd || GetAncestor(view.hwnd, GA_ROOT) != hwnd) continue;
                    applyNativeViewFrame(host, view);
                    if (view.kind != kViewGpuSurface) continue;
                    const double surface_scale = gpuSurfaceScale(view.hwnd);
                    double width = 0;
                    double height = 0;
                    if (gpuSurfaceLogicalSize(view, view.hwnd, surface_scale, &width, &height)) {
                        (void)syncGpuSurfaceGeometry(host, view, width, height, surface_scale);
                    }
                }
#if NATIVE_SDK_HAS_WEBVIEW2
                for (auto &webview_entry : host->webviews) {
                    ChildWebView &webview = webview_entry.second;
                    /* Explicit frames are LOGICAL points scaled to
                     * physical pixels at apply time, so a monitor-scale
                     * change strands them until re-applied here. The
                     * auto-fill main webview stores PHYSICAL client-rect
                     * pixels and already re-derived them in the WM_SIZE
                     * that the SetWindowPos above dispatched, so it is
                     * skipped. */
                    if (!webview.frame_explicit) continue;
                    if (!webview.hwnd || GetAncestor(webview.hwnd, GA_ROOT) != hwnd) continue;
                    applyWebViewFrame(webview);
                }
#endif
                return 0;
            }
            break;
        case WM_TIMER:
            if (host && wparam == kFrameTimerId) {
                for (auto &entry : host->windows) {
                    if (entry.second.hwnd == hwnd) {
                        showDeferredWindowIfDeadlinePassed(entry.second);
                        break;
                    }
                }
                for (auto &entry : host->windows) emit(host, entry.second, kFrame);
            }
            return 0;
        case WM_WINDOWPOSCHANGING:
            clampChromelessMaximizedFrame(host, hwnd, reinterpret_cast<WINDOWPOS *>(lparam));
            break;
        case WM_GETMINMAXINFO:
            applyChromelessMaximizedBounds(host, hwnd, reinterpret_cast<MINMAXINFO *>(lparam));
            if (host) {
                for (auto &entry : host->windows) {
                    Window &window = entry.second;
                    if (window.hwnd != hwnd) continue;
                    if (window.min_width <= 0 && window.min_height <= 0) break;
                    /* The declared floor is a CONTENT size in LOGICAL
                     * points; scale to physical pixels at this window's
                     * DPI, then convert to the outer track size through
                     * the same frame insets the create path uses. */
                    const UINT dpi = dpiForWindow(hwnd);
                    const double scale = (double)dpi / 96.0;
                    const double min_content_width = window.min_width > 0 ? window.min_width * scale : 0;
                    const double min_content_height = window.min_height > 0 ? window.min_height * scale : 0;
                    const SIZE outer = outerSizeForContent(window, window.frame_style, window.frame_ex_style, GetMenu(hwnd) != nullptr, min_content_width, min_content_height, dpi);
                    MINMAXINFO *info = reinterpret_cast<MINMAXINFO *>(lparam);
                    if (window.min_width > 0) info->ptMinTrackSize.x = outer.cx;
                    if (window.min_height > 0) info->ptMinTrackSize.y = outer.cy;
                    return 0;
                }
            }
            break;
        case WM_SETTINGCHANGE:
        case WM_THEMECHANGED:
        case WM_SYSCOLORCHANGE:
            if (host) emitAppearanceIfChanged(host, false);
            break;
        case WM_QUERYENDSESSION:
            /* Always yes: the SDK has no quit veto (close_policy governs
             * the user's close only). Nothing happens until WM_ENDSESSION
             * confirms the end; another application may still cancel. */
            return TRUE;
        case WM_ENDSESSION:
            /* wParam FALSE: the session goes on. Nothing was done at the
             * query, so there is nothing to undo. */
            if (host && wparam) endSession(host);
            return 0;
        case WM_CLOSE:
            /* A session end is unwinding a dispatch (endSession): the
             * loop exits once it does, so Restart Manager's follow-up
             * close neither hides nor destroys anything. */
            if (host && host->session_ending) return 0;
            /* close_policy .hide: the user's close (caption X, Alt+F4)
             * hides the window instead of destroying it — the hwnd and
             * every view stay live, the app keeps running behind its
             * tray icon, and the frame event reports the hidden state.
             * Runtime-initiated closes call DestroyWindow directly
             * (native_sdk_windows_close_window) and bypass this hook. */
            if (host) {
                for (auto &entry : host->windows) {
                    if (entry.second.hwnd == hwnd && entry.second.close_policy == 1) {
                        /* The hide is honest only while a tray icon is
                         * live and shown: SW_HIDE removes the taskbar
                         * entry and Windows has no dock-reopen path, so
                         * without a visible tray the hidden window is a
                         * running, invisible, unreachable app.
                         * tray_active is set only when Shell_NotifyIcon
                         * actually added the icon, so a declared tray
                         * whose creation FAILED at runtime lands here
                         * too, as does one the app hid. The trade:
                         * consulting the live state at close time means
                         * a close that arrives before the app installs or
                         * shows its tray (or after it removes or hides
                         * it) really closes — a loud, visible close beats
                         * a silently stranded process. */
                        if (!host->tray_active || !host->tray_visible) {
                            fprintf(stderr, "native-sdk: close_policy \"hide\" downgraded to a real close: no visible tray icon exists (tray creation failed, no status item was installed, or the app hid it), so a hidden window would have no re-show affordance\n");
                            break;
                        }
                        entry.second.policy_hidden = true;
                        ShowWindow(hwnd, SW_HIDE);
                        emit(host, entry.second, kWindowFrame);
                        return 0;
                    }
                }
            }
            DestroyWindow(hwnd);
            return 0;
        case WM_DESTROY:
            if (host) {
                for (auto &entry : host->windows) {
                    if (entry.second.hwnd == hwnd) {
                        /* The last settle point and the last live frame,
                         * while the native window still answers: the
                         * close event below and the placement query the
                         * runtime's save makes after it read these. */
                        settleWindowPlacement(entry.second);
                        refreshLiveGeometry(entry.second);
                        entry.second.in_size_move = false;
                        cancelDialogsForWindow(host, entry.first);
                        destroyNativeViewsForWindow(host, entry.first);
                        destroyChildWebViewsForWindow(host, entry.first);
                        entry.second.hwnd = nullptr;
                        entry.second.top_resize_strip = nullptr;
                        /* Destroyed means closed, never hidden. */
                        entry.second.policy_hidden = false;
                        emit(host, entry.second, kWindowFrame);
                    }
                }
                bool any_open = false;
                for (auto &entry : host->windows) any_open = any_open || entry.second.hwnd;
                if (!any_open) PostQuitMessage(0);
            }
            return 0;
    }
    return DefWindowProcW(hwnd, message, wparam, lparam);
}

static ATOM registerClass(Host *host) {
    WNDCLASSEXW wc = {};
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = windowProc;
    wc.hInstance = host->instance;
    wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
    wc.hbrBackground = reinterpret_cast<HBRUSH>(COLOR_WINDOW + 1);
    wc.lpszClassName = L"NativeSdkWindowsHost";
    return RegisterClassExW(&wc);
}

static DWORD windowExtendedStyle(const Window &window) {
    DWORD style = 0;
    /* WS_EX_TRANSPARENT passes input through to other processes only
     * for a layered window. Click-through is orthogonal to per-pixel
     * transparency, so an otherwise opaque click-through window still
     * uses a layered surface whose constant alpha is fixed at 255 below. */
    if (window.transparent || window.click_through) style |= WS_EX_LAYERED;
    if (window.always_on_top) style |= WS_EX_TOPMOST;
    if (window.click_through) style |= WS_EX_TRANSPARENT;
    return style;
}

static bool createNativeWindow(Host *host, Window &window) {
    /* UpdateLayeredWindow replaces the complete top-level image: Win32
     * non-client chrome and HMENU pixels are not redirected into it.
     * Canvas children have an explicit software composition path below,
     * but accepting either kind of OS chrome would create an invisible
     * titlebar/menu with live hit targets. */
    if (window.transparent && (!windowIsChromeless(window) || !host->menus.empty())) return false;
    registerClass(host);
    std::wstring title = widen(window.title.empty() ? host->window_title : window.title);
    /* ALL titlebar styles keep the full overlapped frame. The hidden
     * styles do NOT drop to WS_POPUP: real Windows apps with custom
     * titlebars keep the system frame and the DWM caption buttons and
     * extend their own drawing into the caption band — the band itself
     * is reclaimed in WM_NCCALCSIZE, everything else stays standard. */
    DWORD style = WS_OVERLAPPEDWINDOW;
    if (!window.resizable) style &= ~(WS_THICKFRAME | WS_MAXIMIZEBOX);
    if (windowIsChromeless(window)) {
        /* Chromeless: the caption-less popup shape — no caption band,
         * no DWM caption buttons, nothing drawn. WS_SYSMENU and
         * WS_MINIMIZEBOX keep the REAL window verbs alive (taskbar
         * right-click, the host's close/minimize entrypoints) without
         * drawing anything; the resize frame stays when the window is
         * resizable. */
        style = WS_POPUP | WS_SYSMENU | WS_MINIMIZEBOX;
        if (window.resizable) style |= WS_THICKFRAME | WS_MAXIMIZEBOX;
    }
    window.frame_style = style;
    window.frame_ex_style = windowExtendedStyle(window);
    /* The requested frame is a CONTENT size in LOGICAL points (the
     * other hosts size the content area); scale it to physical pixels
     * at the DPI the window opens at, then grow it by the style's normal
     * frame insets so the client rect lands at the request. The menu bar
     * is attached after creation, so account for it here when menus are
     * declared.
     *
     * A restored or explicit frame opens at its origin (a content origin
     * in physical screen pixels, see WindowPlacementCache), on the
     * monitor it names and at that monitor's DPI, under the restore
     * policy (positionedOuterRect). A default frame keeps the OS's own
     * placement, sized at the system DPI (re-sized below if the OS puts
     * it on a monitor of another scale). */
    const bool has_menu = !host->menus.empty();
    UINT dpi = systemDpi();
    int outer_x = CW_USEDEFAULT;
    int outer_y = CW_USEDEFAULT;
    LONG outer_width = 0;
    LONG outer_height = 0;
    if (window.initial_placement == kInitialPlacementRestored || window.initial_placement == kInitialPlacementExplicit) {
        const RECT outer = positionedOuterRect(window, has_menu, &dpi);
        outer_x = outer.left;
        outer_y = outer.top;
        outer_width = outer.right - outer.left;
        outer_height = outer.bottom - outer.top;
    } else {
        const double scale = (double)dpi / 96.0;
        const SIZE outer = outerSizeForContent(window, style, window.frame_ex_style, has_menu, window.width * scale, window.height * scale, dpi);
        outer_width = outer.cx;
        outer_height = outer.cy;
    }
    /* Opening maximized: WS_MAXIMIZE at create is the one Win32 shape of
     * a window that is maximized while still HIDDEN, with the create rect
     * as the normal frame Restore returns to (on the monitor it names).
     * Every show path then reveals it in that state: SW_SHOW and
     * SW_SHOWNA keep a window's current state (passiveShowCommand picks
     * SW_SHOWNA for the no-activate paths), so it opens maximized whether
     * it shows now, on its first present, or when a hidden window is
     * first shown, and whether or not the show activates it. A
     * non-resizable window is never maximized. */
    const bool open_maximized = window.initial_maximized && window.resizable;
    HWND hwnd = CreateWindowExW(
        window.frame_ex_style,
        L"NativeSdkWindowsHost",
        title.c_str(),
        style | (open_maximized ? WS_MAXIMIZE : 0),
        outer_x,
        outer_y,
        outer_width,
        outer_height,
        nullptr,
        nullptr,
        host->instance,
        host);
    if (!hwnd) return false;
    DragAcceptFiles(hwnd, TRUE);
    window.hwnd = hwnd;
    /* The maximized state the runtime learns from this create (the
     * returned info, or the startup frame event), not a transition. */
    window.maximized = IsZoomed(hwnd) != FALSE;
    window.deferred_show_started_ms = window.show_on_first_present ? GetTickCount64() : 0;
    if (window.click_through && !window.transparent &&
        !SetLayeredWindowAttributes(hwnd, 0, 255, LWA_ALPHA)) {
        DestroyWindow(hwnd);
        window.hwnd = nullptr;
        return false;
    }
    /* Seed the placement cache before anything below can dispatch a
     * frame event (attaching the menu bar moves the client and sends
     * WM_MOVE): the runtime saves on frame events, and without an answer
     * it would save the event's live frame (a maximized client rect). The
     * menu bar is not attached yet, so pass the fact the window was sized
     * for. */
    settleWindowPlacement(window, has_menu);
    applyMenusToWindow(host, window);
    /* A per-monitor-aware window takes the DPI of the monitor it is
     * created on, and no WM_DPICHANGED follows. If that is not the DPI
     * the frame was sized at (a rect straddling monitors of different
     * scales, or the OS's default position), re-size a normal window at
     * the DPI it got, keeping its content origin; that resize settles
     * like any other. */
    const UINT created_dpi = dpiForWindow(hwnd);
    RECT created = {};
    if (created_dpi != dpi && !window.maximized && GetWindowRect(hwnd, &created)) {
        const RECT insets = normalFrameInsets(window, style, window.frame_ex_style, has_menu, dpi);
        const RECT outer = outerRectAtContentOrigin(window, has_menu, created.left + insets.left, created.top + insets.top, created_dpi);
        SetWindowPos(hwnd, nullptr, outer.left, outer.top, outer.right - outer.left, outer.bottom - outer.top, SWP_NOZORDER | SWP_NOACTIVATE);
    }
    /* Settle against the menu bar the window really has now; a change
     * from the seed (a menu bar that failed to attach) is reported. */
    if (settleWindowPlacement(window)) emit(host, window, kWindowFrame);
    applyWindowIcon(host, hwnd);
    /* Before the first show, so a dark-scheme launch never flashes a
     * light caption. */
    applyStandardTitlebarColorScheme(window);
    if (windowUsesHiddenTitlebar(window)) applyHiddenTitlebarFrame(window);
    if (windowReclaimsTopFrame(window)) {
        /* The create-time WM_NCCALCSIZE ran before this window was
         * registered under its HWND, so the custom calc did not apply;
         * force one now that the map entry resolves. The callers keep
         * `window` referencing the stored map entry for exactly this. */
        SetWindowPos(hwnd, nullptr, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
        syncTopResizeStrip(host, window.id);
    }
    if (window.maximized && windowIsChromeless(window)) {
        /* The create-time maximize ran before the window was registered
         * too, so WM_GETMINMAXINFO and WM_WINDOWPOSCHANGING could not
         * apply the chromeless maximized frame (the work area, where a
         * caption-less window would otherwise cover the whole monitor);
         * a sized SetWindowPos re-derives it from the monitor now. */
        RECT maximized = {};
        if (GetWindowRect(hwnd, &maximized)) {
            SetWindowPos(hwnd, nullptr, maximized.left, maximized.top, maximized.right - maximized.left, maximized.bottom - maximized.top, SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
        }
    }
    /* Initialize WS_EX_LAYERED through the same per-pixel path used by
     * canvas presents. A layered HWND is otherwise not displayable until
     * SetLayeredWindowAttributes or UpdateLayeredWindow has succeeded. */
    if (window.transparent && !presentTransparentWindow(host, window)) {
        DestroyWindow(hwnd);
        window.hwnd = nullptr;
        return false;
    }
    if (!window.show_on_first_present && !window.policy_hidden) {
        showWindowImplicit(window);
    }
    SetTimer(hwnd, kFrameTimerId, 16, nullptr);
    refreshLiveGeometry(window);
    return true;
}

/* ------------------------------------------------------------- dialogs */

static DialogRequest openDialogSpec(const WindowsOpenDialogOpts *opts) {
    DialogRequest spec;
    spec.kind = kDialogOpen;
    spec.title = slice(opts->title, opts->title_len);
    spec.default_path = slice(opts->default_path, opts->default_path_len);
    spec.extensions = slice(opts->extensions, opts->extensions_len);
    spec.allow_directories = opts->allow_directories != 0;
    spec.allow_multiple = opts->allow_multiple != 0;
    return spec;
}

static DialogRequest saveDialogSpec(const WindowsSaveDialogOpts *opts) {
    DialogRequest spec;
    spec.kind = kDialogSave;
    spec.title = slice(opts->title, opts->title_len);
    spec.default_path = slice(opts->default_path, opts->default_path_len);
    spec.default_name = slice(opts->default_name, opts->default_name_len);
    spec.extensions = slice(opts->extensions, opts->extensions_len);
    return spec;
}

static DialogRequest messageDialogSpec(const WindowsMessageDialogOpts *opts) {
    DialogRequest spec;
    spec.kind = kDialogMessage;
    spec.style = opts->style;
    spec.title = slice(opts->title, opts->title_len);
    spec.message = slice(opts->message, opts->message_len);
    spec.informative_text = slice(opts->informative_text, opts->informative_text_len);
    spec.primary_button = slice(opts->primary_button, opts->primary_button_len);
    spec.secondary_button = slice(opts->secondary_button, opts->secondary_button_len);
    spec.tertiary_button = slice(opts->tertiary_button, opts->tertiary_button_len);
    spec.cancel_role = opts->cancel_role;
    return spec;
}

/* Show an open dialog modally on the calling thread, which has COM
 * initialized. S_OK with the chosen paths, or the failure Show reported
 * (HRESULT_FROM_WIN32(ERROR_CANCELLED) when the user cancelled). */
static HRESULT showOpenDialogOn(HWND owner, const DialogRequest &spec, std::vector<std::wstring> *paths) {
    IFileOpenDialog *dialog = nullptr;
    HRESULT hr = CoCreateInstance(CLSID_FileOpenDialog, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dialog));
    if (FAILED(hr) || !dialog) return FAILED(hr) ? hr : E_FAIL;

    DWORD options = 0;
    if (SUCCEEDED(dialog->GetOptions(&options))) {
        options |= FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST;
        if (spec.allow_directories) options |= FOS_PICKFOLDERS;
        else options |= FOS_FILEMUSTEXIST;
        if (spec.allow_multiple) options |= FOS_ALLOWMULTISELECT;
        dialog->SetOptions(options);
    }
    setDialogTitle(dialog, spec.title.data(), spec.title.size());
    setDialogFolder(dialog, spec.default_path.data(), spec.default_path.size());
    if (!spec.allow_directories) setDialogFilters(dialog, spec.extensions.data(), spec.extensions.size());

    hr = dialog->Show(owner);
    if (SUCCEEDED(hr)) {
        IShellItemArray *items = nullptr;
        if (SUCCEEDED(dialog->GetResults(&items)) && items) {
            DWORD count = 0;
            items->GetCount(&count);
            for (DWORD index = 0; index < count; ++index) {
                IShellItem *item = nullptr;
                if (SUCCEEDED(items->GetItemAt(index, &item)) && item) {
                    PWSTR path = nullptr;
                    if (SUCCEEDED(item->GetDisplayName(SIGDN_FILESYSPATH, &path)) && path) {
                        paths->push_back(std::wstring(path));
                        CoTaskMemFree(path);
                    }
                    item->Release();
                }
            }
            items->Release();
        }
    }
    dialog->Release();
    return hr;
}

/* The save dialog's counterpart of showOpenDialogOn. */
static HRESULT showSaveDialogOn(HWND owner, const DialogRequest &spec, std::wstring *path) {
    IFileSaveDialog *dialog = nullptr;
    HRESULT hr = CoCreateInstance(CLSID_FileSaveDialog, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dialog));
    if (FAILED(hr) || !dialog) return FAILED(hr) ? hr : E_FAIL;

    DWORD options = 0;
    if (SUCCEEDED(dialog->GetOptions(&options))) dialog->SetOptions(options | FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST);
    setDialogTitle(dialog, spec.title.data(), spec.title.size());
    setDialogFolder(dialog, spec.default_path.data(), spec.default_path.size());
    setDialogFilters(dialog, spec.extensions.data(), spec.extensions.size());
    std::wstring default_name = widen(spec.default_name);
    if (!default_name.empty()) dialog->SetFileName(default_name.c_str());

    hr = dialog->Show(owner);
    if (SUCCEEDED(hr)) {
        IShellItem *item = nullptr;
        if (SUCCEEDED(dialog->GetResult(&item)) && item) {
            PWSTR chosen = nullptr;
            if (SUCCEEDED(item->GetDisplayName(SIGDN_FILESYSPATH, &chosen)) && chosen) {
                *path = std::wstring(chosen);
                CoTaskMemFree(chosen);
            }
            item->Release();
        }
    }
    dialog->Release();
    return hr;
}

/* TaskDialogIndirect is a comctl32 v6 export: it only resolves when the
 * process activates the v6 side-by-side assembly (application manifest).
 * A static import would abort the whole process at load time with
 * STATUS_ENTRYPOINT_NOT_FOUND on the system default v5, so it is resolved
 * dynamically, and null sends callers to MessageBoxW (fixed button
 * captions, same 0/1/2 result contract). */
using TaskDialogIndirectFn = HRESULT(WINAPI *)(const TASKDIALOGCONFIG *, int *, int *, BOOL *);

static TaskDialogIndirectFn taskDialogIndirect() {
    static TaskDialogIndirectFn task_dialog = reinterpret_cast<TaskDialogIndirectFn>(
        reinterpret_cast<void *>(GetProcAddress(GetModuleHandleW(L"comctl32.dll"), "TaskDialogIndirect")));
    return task_dialog;
}

/* Run a message dialog as a task dialog. *pressed is 100, 101 or 102 for
 * the primary, secondary or tertiary button, and IDCANCEL when it was
 * closed without one (Esc, the close button, WM_CLOSE). */
static HRESULT runTaskDialog(TaskDialogIndirectFn task_dialog, HWND owner, const DialogRequest &spec, int *pressed) {
    std::wstring title = widen(spec.title);
    std::wstring message = widen(spec.message);
    std::wstring informative = widen(spec.informative_text);
    std::wstring primary = widen(spec.primary_button);
    std::wstring secondary = widen(spec.secondary_button);
    std::wstring tertiary = widen(spec.tertiary_button);
    if (primary.empty()) primary = L"OK";

    TASKDIALOG_BUTTON buttons[3] = {};
    int button_count = 0;
    buttons[button_count++] = { 100, primary.c_str() };
    if (!secondary.empty()) buttons[button_count++] = { 101, secondary.c_str() };
    if (!tertiary.empty()) buttons[button_count++] = { 102, tertiary.c_str() };

    TASKDIALOGCONFIG config = {};
    config.cbSize = sizeof(config);
    config.hwndParent = owner;
    config.dwFlags = TDF_ALLOW_DIALOG_CANCELLATION;
    config.pszWindowTitle = title.empty() ? L"native-sdk" : title.c_str();
    config.pszMainInstruction = message.empty() ? config.pszWindowTitle : message.c_str();
    config.pszContent = informative.empty() ? nullptr : informative.c_str();
    config.cButtons = static_cast<UINT>(button_count);
    config.pButtons = buttons;
    config.nDefaultButton = 100;
    config.pszMainIcon = spec.style == 2 ? TD_ERROR_ICON : (spec.style == 1 ? TD_WARNING_ICON : TD_INFORMATION_ICON);
    *pressed = 100;
    return task_dialog(&config, pressed, nullptr, nullptr);
}

/* A user dismissal without a cancel role has no asynchronous answer.
 * The legacy synchronous API requires a visible button. */
static int taskDialogButton(const DialogRequest &spec, int pressed, bool synchronous) {
    if (pressed >= 100 && pressed <= 102) return pressed - 100;
    if (pressed == IDCANCEL) {
        if (spec.cancel_role) return spec.cancel_role;
        if (synchronous) {
            auto buttons = native_sdk_dialog_buttons(!spec.secondary_button.empty(), !spec.tertiary_button.empty());
            return buttons.roles[buttons.count > 1 ? 1 : 0];
        }
    }
    return synchronous ? NATIVE_SDK_DIALOG_PRIMARY : -1;
}

/* The comctl32 v5 fallback: MessageBoxW, returning its IDOK-style code
 * (0 when it failed). messageBoxButton maps that to 0/1/2. */
static int runMessageBox(HWND owner, const DialogRequest &spec) {
    const int button_count = 1 + (spec.secondary_button.empty() ? 0 : 1) + (spec.tertiary_button.empty() ? 0 : 1);
    UINT type = MB_OK;
    if (button_count == 2) type = MB_OKCANCEL;
    if (button_count == 3) type = MB_YESNOCANCEL;
    type |= spec.style == 2 ? MB_ICONERROR : (spec.style == 1 ? MB_ICONWARNING : MB_ICONINFORMATION);
    std::wstring title = widen(spec.title);
    std::wstring text = widen(spec.message);
    std::wstring informative = widen(spec.informative_text);
    if (!informative.empty()) {
        if (!text.empty()) text += L"\n\n";
        text += informative;
    }
    return MessageBoxW(owner, text.c_str(), title.empty() ? L"native-sdk" : title.c_str(), type);
}

static int messageBoxButton(const DialogRequest &spec, int result) {
    if (result == IDCANCEL && spec.cancel_role) return spec.cancel_role;
    if (!spec.secondary_button.empty() && !spec.tertiary_button.empty()) {
        // With three fixed captions, No takes the role left over after Cancel.
        if (result == IDNO) {
            return spec.cancel_role == NATIVE_SDK_DIALOG_SECONDARY ? NATIVE_SDK_DIALOG_TERTIARY : NATIVE_SDK_DIALOG_SECONDARY;
        }
        if (result == IDCANCEL) return 2;
        return 0;
    }
    if (result == IDCANCEL) return 1;
    return 0;
}

/* The request a dialog thread is running, for dialogCreateHook. */
thread_local DialogRequest *t_dialog_request = nullptr;
thread_local DialogQueue *t_dialog_queue = nullptr;

/* A dialog thread's WH_CALLWNDPROC hook: a dialog the app cancelled
 * before its window existed closes as soon as that window is set up. A
 * cancel after this point finds the window (cancelDialog). */
static LRESULT CALLBACK dialogCreateHook(int code, WPARAM wparam, LPARAM lparam) {
    if (code == HC_ACTION && t_dialog_request && t_dialog_queue) {
        const CWPSTRUCT *sent = reinterpret_cast<const CWPSTRUCT *>(lparam);
        if (sent->message == WM_INITDIALOG && (GetWindowLongPtrW(sent->hwnd, GWL_STYLE) & WS_CHILD) == 0) {
            std::lock_guard<std::mutex> lock(t_dialog_queue->mutex);
            if (t_dialog_request->cancel_requested) PostMessageW(sent->hwnd, WM_CLOSE, 0, 0);
        }
    }
    return CallNextHookEx(nullptr, code, wparam, lparam);
}

static void runDialogRequest(DialogRequest &request) {
    if (request.kind == kDialogOpen || request.kind == kDialogSave) {
        std::vector<std::wstring> paths;
        HRESULT hr = S_OK;
        if (request.kind == kDialogOpen) {
            hr = showOpenDialogOn(request.owner, request, &paths);
        } else {
            std::wstring path;
            hr = showSaveDialogOn(request.owner, request, &path);
            if (!path.empty()) paths.push_back(path);
        }
        for (const std::wstring &path : paths) {
            std::string utf8 = narrow(path);
            if (!utf8.empty()) request.paths.push_back(utf8);
        }
        if (SUCCEEDED(hr)) {
            request.outcome = request.paths.empty() ? kDialogCancelled : kDialogSelected;
        } else {
            request.outcome = hr == HRESULT_FROM_WIN32(ERROR_CANCELLED) ? kDialogCancelled : kDialogFailed;
        }
        return;
    }
    if (TaskDialogIndirectFn task_dialog = taskDialogIndirect()) {
        int pressed = 100;
        const HRESULT hr = runTaskDialog(task_dialog, request.owner, request, &pressed);
        if (FAILED(hr)) {
            request.outcome = kDialogFailed;
        } else {
            const int button = taskDialogButton(request, pressed, false);
            if (button >= 0) {
                request.button = button;
                request.outcome = kDialogSelected;
            }
        }
        return;
    }
    const int result = runMessageBox(request.owner, request);
    if (result == 0) {
        request.outcome = kDialogFailed;
    } else {
        request.outcome = kDialogSelected;
        request.button = messageBoxButton(request, result);
    }
}

/* A dialog thread: a single-threaded apartment of its own, running the
 * dialog modally, then queueing the result and waking the loop. */
static void runDialogThread(std::shared_ptr<DialogQueue> queue, std::shared_ptr<DialogRequest> request) {
    bool cancel_requested = false;
    {
        std::lock_guard<std::mutex> lock(queue->mutex);
        request->thread_id = GetCurrentThreadId();
        cancel_requested = request->cancel_requested;
    }
    if (!cancel_requested) {
        bool uninitialize = false;
        if (initializeCom(&uninitialize)) {
            t_dialog_request = request.get();
            t_dialog_queue = queue.get();
            HHOOK hook = SetWindowsHookExW(WH_CALLWNDPROC, dialogCreateHook, nullptr, GetCurrentThreadId());
            runDialogRequest(*request);
            if (hook) UnhookWindowsHookEx(hook);
            t_dialog_request = nullptr;
            t_dialog_queue = nullptr;
            finishCom(uninitialize);
        } else {
            request->outcome = kDialogFailed;
        }
    }
    std::lock_guard<std::mutex> lock(queue->mutex);
    // WM_CLOSE from cancelDialog or owner teardown is not a user choice.
    if (request->kind == kDialogMessage && request->cancel_requested) request->outcome = kDialogCancelled;
    request->thread_id = 0;
    queue->finished.push_back(request);
    if (queue->loop_window) PostMessageW(queue->loop_window, kWakeMessage, 0, 0);
}

/* Posted to every dialog window of a dialog thread, the top one first,
 * so a save dialog's overwrite prompt closes before the dialog that
 * raised it. Other top-level windows of the thread (COM's) are left
 * alone. */
static BOOL CALLBACK closeDialogWindow(HWND hwnd, LPARAM lparam) {
    (void)lparam;
    wchar_t class_name[8] = {};
    if (GetClassNameW(hwnd, class_name, 8) > 0 && wcscmp(class_name, L"#32770") == 0) PostMessageW(hwnd, WM_CLOSE, 0, 0);
    return TRUE;
}

/* Close a dialog early; it reports through its thread like any other
 * finish. One whose window does not exist yet closes from
 * dialogCreateHook, and one whose thread has not started never shows. */
static void cancelDialog(Host *host, DialogRequest &dialog) {
    DWORD thread_id = 0;
    {
        std::lock_guard<std::mutex> lock(host->dialog_queue->mutex);
        dialog.cancel_requested = true;
        thread_id = dialog.thread_id;
    }
    if (thread_id != 0) EnumThreadWindows(thread_id, closeDialogWindow, 0);
}

/* A closing window takes its dialogs down with it. */
static void cancelDialogsForWindow(Host *host, uint64_t window_id) {
    for (auto &entry : host->dialogs) {
        if (entry.second->parent_window_id == window_id) cancelDialog(host, *entry.second);
    }
}

/* Host teardown: every dialog closes, and the threads finish without the
 * loop. Results already queued are dropped with the queue. */
static void cancelAllDialogs(Host *host) {
    for (auto &entry : host->dialogs) cancelDialog(host, *entry.second);
    host->dialogs.clear();
    std::lock_guard<std::mutex> lock(host->dialog_queue->mutex);
    host->dialog_queue->loop_window = nullptr;
    host->dialog_queue->finished.clear();
}

/* Close one download's save dialog; its thread then reports no answer. */
[[maybe_unused]] static void cancelDownloadPrompt(Host *host, DownloadPrompt &prompt) {
    DWORD thread_id = 0;
    {
        std::lock_guard<std::mutex> lock(host->download_prompt_queue->mutex);
        prompt.cancel_requested = true;
        thread_id = prompt.thread_id;
    }
    if (thread_id != 0) EnumThreadWindows(thread_id, closeDialogWindow, 0);
}

/* A view's engine is going away: the view or its window closed (state
 * cancelled), or the browser process that served it exited (failed).
 * WebView2 raises nothing more for its downloads, so they end here, on the
 * loop thread and before the controller closes: a save dialog still open
 * closes and its download, which never had a destination, is cancelled; a
 * download writing its file is cancelled with the view, or failed with its
 * browser. */
static void endViewDownloads(Host *host, uint64_t window_id, const std::string &label, int state) {
#if NATIVE_SDK_HAS_WEBVIEW2
    for (auto it = host->pending_downloads.begin(); it != host->pending_downloads.end();) {
        PendingDownload &pending = it->second;
        if (pending.window_id != window_id || pending.label != label) {
            ++it;
            continue;
        }
        cancelDownloadPrompt(host, *pending.prompt);
        pending.args->put_Cancel(TRUE);
        pending.deferral->Complete();
        reportDownload(host, it->first, window_id, label, kWebViewDownloadCancelled, pending.url, std::string());
        it = host->pending_downloads.erase(it);
    }
    for (auto it = host->active_downloads.begin(); it != host->active_downloads.end();) {
        ActiveDownload &active = it->second;
        if (active.window_id != window_id || active.label != label) {
            ++it;
            continue;
        }
        active.operation->remove_StateChanged(active.state_token);
        if (state == kWebViewDownloadCancelled) active.operation->Cancel();
        reportDownload(host, it->first, window_id, label, state, active.url, active.path);
        it = host->active_downloads.erase(it);
    }
#else
    (void)host;
    (void)window_id;
    (void)label;
    (void)state;
#endif
}

/* The loop window's kDownloadPromptMessage: each download whose save
 * dialog answered takes the chosen file, or is cancelled. */
static void finishDownloadPrompts(Host *host) {
#if NATIVE_SDK_HAS_WEBVIEW2
    for (;;) {
        std::shared_ptr<DownloadPrompt> prompt;
        {
            std::lock_guard<std::mutex> lock(host->download_prompt_queue->mutex);
            if (host->download_prompt_queue->finished.empty()) return;
            prompt = host->download_prompt_queue->finished.front();
            host->download_prompt_queue->finished.pop_front();
        }
        auto found = host->pending_downloads.find(prompt->id);
        if (found == host->pending_downloads.end()) continue;
        PendingDownload pending = std::move(found->second);
        host->pending_downloads.erase(found);
        if (!prompt->chosen.empty() && SUCCEEDED(pending.args->put_ResultFilePath(prompt->chosen.c_str()))) {
            trackDownload(host, prompt->id, pending.operation, pending.window_id, pending.label, pending.url, narrow(prompt->chosen));
        } else {
            pending.args->put_Cancel(TRUE);
            reportDownload(host, prompt->id, pending.window_id, pending.label, kWebViewDownloadCancelled, pending.url, std::string());
        }
        pending.deferral->Complete();
    }
#else
    (void)host;
#endif
}

/* Host teardown: save dialogs close and their downloads are cancelled
 * here, since no loop will finish them; the WebView2 objects are released
 * on this thread, before the controllers close. */
static void cancelAllDownloads(Host *host) {
    {
        std::lock_guard<std::mutex> lock(host->download_prompt_queue->mutex);
        host->download_prompt_queue->loop_window = nullptr;
        host->download_prompt_queue->finished.clear();
    }
#if NATIVE_SDK_HAS_WEBVIEW2
    for (auto &entry : host->pending_downloads) {
        cancelDownloadPrompt(host, *entry.second.prompt);
        entry.second.args->put_Cancel(TRUE);
        entry.second.deferral->Complete();
    }
    host->pending_downloads.clear();
    for (auto &entry : host->active_downloads) entry.second.operation->remove_StateChanged(entry.second.state_token);
    host->active_downloads.clear();
#endif
}

} // namespace

extern "C" {

int native_sdk_windows_load_window_webview(Host *host, uint64_t window_id, const char *source, size_t source_len, int source_kind, const char *asset_root, size_t asset_root_len, const char *asset_entry, size_t asset_entry_len, const char *asset_origin, size_t asset_origin_len, int spa_fallback);
void native_sdk_windows_bridge_respond_window(Host *host, uint64_t window_id, const char *response, size_t response_len);
void native_sdk_windows_bridge_respond_webview(Host *host, uint64_t window_id, const char *webview_label, size_t webview_label_len, const char *response, size_t response_len);
size_t native_sdk_windows_clipboard_read_data(Host *host, const char *mime_type, size_t mime_type_len, char *buffer, size_t buffer_len);
int native_sdk_windows_clipboard_write_data(Host *host, const char *mime_type, size_t mime_type_len, const char *bytes, size_t bytes_len);
void native_sdk_windows_cancel_timer(Host *host, uint64_t timer_id);

Host *native_sdk_windows_create(const char *app_name, size_t app_name_len, const char *window_title, size_t window_title_len, const char *bundle_id, size_t bundle_id_len, const char *icon_path, size_t icon_path_len, const char *window_label, size_t window_label_len, double x, double y, double width, double height, int restore_frame, int initial_placement, int restore_policy, int resizable, int titlebar_style, double min_width, double min_height, int show_policy, uint32_t window_flags) {
    (void)restore_frame;
    INITCOMMONCONTROLSEX controls = {};
    controls.dwSize = sizeof(controls);
    controls.dwICC = ICC_PROGRESS_CLASS | ICC_TAB_CLASSES;
    InitCommonControlsEx(&controls);

    Host *host = new Host();
    /* The WebView2 environment factory requires a single-threaded
     * apartment on the calling thread; without one it fails with
     * CO_E_NOTINITIALIZED. Create, run, and destroy all execute on the
     * app's main thread, so one init here pairs with the CoUninitialize
     * at the end of native_sdk_windows_destroy — after the controllers
     * are closed. S_FALSE (already initialized) still pairs;
     * RPC_E_CHANGED_MODE (an MTA got there first) leaves nothing to
     * balance. */
    host->com_initialized = SUCCEEDED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE));
    /* The loop window exists before any app window and for the host's
     * whole life, so wakes and timers have a target from the start. */
    HWND loop_window = createLoopWindow(host);
    if (!loop_window) {
        const bool com_initialized = host->com_initialized;
        delete host;
        if (com_initialized) CoUninitialize();
        return nullptr;
    }
    host->loop_window.store(loop_window, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lock(host->dialog_queue->mutex);
        host->dialog_queue->loop_window = loop_window;
    }
    {
        std::lock_guard<std::mutex> lock(host->download_prompt_queue->mutex);
        host->download_prompt_queue->loop_window = loop_window;
    }
    /* Delivered on this thread's loop (setAppActive). */
    g_activation_host = host;
    host->foreground_hook = SetWinEventHook(EVENT_SYSTEM_FOREGROUND, EVENT_SYSTEM_FOREGROUND, nullptr, foregroundChanged, 0, 0, WINEVENT_OUTOFCONTEXT);
    /* One hardware Direct2D/DirectWrite resource domain for every canvas
     * child. Creation also requires the in-memory font and constrained
     * fallback seams: without them packet text cannot match engine layout,
     * so the renderer refuses cleanly into the pixel fallback. */
    host->gpu_renderer = createWindowsGpuRenderer();
    host->app_name = slice(app_name, app_name_len);
    host->window_title = slice(window_title, window_title_len);
    host->bundle_id = slice(bundle_id, bundle_id_len);
    /* The taskbar groups and pins windows by AppUserModelID. Name the
     * process by its bundle id, the id the installer's Start menu
     * shortcut carries, so the taskbar follows the app instead of the
     * path of the executable that happened to start it. */
    if (!host->bundle_id.empty()) {
        const std::wstring app_user_model_id = widen(host->bundle_id);
        SetCurrentProcessExplicitAppUserModelID(app_user_model_id.c_str());
    }
    host->icon_path = slice(icon_path, icon_path_len);
    Window window;
    window.id = 1;
    window.label = slice(window_label, window_label_len);
    window.title = host->window_title.empty() ? host->app_name : host->window_title;
    window.x = x;
    window.y = y;
    window.width = width;
    window.height = height;
    window.resizable = resizable != 0;
    window.titlebar_style = titlebar_style;
    window.min_width = min_width;
    window.min_height = min_height;
    window.transparent = (window_flags & (1u << 0)) != 0;
    window.always_on_top = (window_flags & (1u << 1)) != 0;
    window.click_through = (window_flags & (1u << 2)) != 0;
    window.activate_on_show = (window_flags & (1u << 3)) == 0;
    window.window_drag_regions = (window_flags & (1u << 5)) != 0;
    window.initial_maximized = (window_flags & (1u << 6)) != 0;
    window.initial_placement = initial_placement;
    window.restore_policy = restore_policy;
    window.show_on_first_present = show_policy == 1;
    window.policy_hidden = show_policy == 2;
    host->windows[window.id] = window;
    return host;
}

/* The web profile resolved at startup (see webViewUserDataFolder). The
 * platform layer calls this right after create, before any WebView, and
 * so before the folder is first resolved. */
void native_sdk_windows_set_web_profile(Host *host, const char *path, size_t path_len, int isolated) {
    if (!host || host->webview_user_data_folder_resolved) return;
    host->web_profile = path_len > 0 ? slice(path, path_len) : std::string();
    host->web_profile_isolated = isolated != 0;
}

/* The app's WebView settings, handed over right after create, before any
 * WebView exists; each WebView applies them when its engine starts.
 * context_menu: 0 browser, 1 edit, 2 none. */
void native_sdk_windows_set_webview_features(Host *host, int inspection, int browser_shortcuts, int context_menu, int zoom, int swipe_navigation) {
    if (!host) return;
    host->webview_inspection = inspection != 0;
    host->webview_browser_shortcuts = browser_shortcuts != 0;
    host->webview_context_menu = context_menu == kWebViewContextMenuEdit || context_menu == kWebViewContextMenuNone ? context_menu : kWebViewContextMenuBrowser;
    host->webview_zoom = zoom != 0;
    host->webview_swipe_navigation = swipe_navigation != 0;
}

/* The manifest's webview.downloads and webview.permissions, handed over
 * with the features: downloads 0 ask, 1 downloads_folder, 2 deny; each
 * permission 0 ask, 1 allow, 2 deny. An unknown value asks. */
void native_sdk_windows_set_webview_policies(Host *host, int downloads, int camera, int microphone, int geolocation, int notifications, int clipboard_read) {
    if (!host) return;
    host->webview_downloads = downloads == kWebViewDownloadsFolder || downloads == kWebViewDownloadsDeny ? downloads : kWebViewDownloadsAsk;
    const int permissions[kPermissionKinds] = { camera, microphone, geolocation, notifications, clipboard_read };
    for (size_t index = 0; index < kPermissionKinds; ++index) {
        const int value = permissions[index];
        host->webview_permissions[index] = value == kWebViewPermissionAllow || value == kWebViewPermissionDeny ? value : kWebViewPermissionAsk;
    }
}

void native_sdk_set_web_resource(void *context, const native_sdk_resource_router_t *router) {
    auto *host = static_cast<Host *>(context);
    const auto *old = host->resources;
    host->resources = router;
    if (old) old->cancel(old, nullptr, nullptr);
}

void native_sdk_windows_destroy(Host *host) {
    if (!host) return;
    native_sdk_set_web_resource(host, nullptr);
    audioCaptureStopAll(host);
    /* Retire the loop window first: a wake or frame request from here on
     * finds no target and reports that, instead of posting into a queue
     * nobody will pump again. */
    HWND loop_window = host->loop_window.exchange(nullptr, std::memory_order_acq_rel);
    host->lifetime->alive = false;
    /* Dialog threads outlive the host: close their dialogs and let them
     * finish on their own; their results have nowhere to go. */
    cancelAllDialogs(host);
    cancelAllDownloads(host);
    /* DestroyWindow below dispatches WM_DESTROY/WM_ACTIVATEAPP
     * synchronously through windowProc; the run loop's handler state is
     * already gone by the time destroy is called, so those teardown
     * messages must not emit. */
    host->callback = nullptr;
    host->bridge_callback = nullptr;
    if (host->foreground_hook) UnhookWinEvent(host->foreground_hook);
    host->foreground_hook = nullptr;
    if (g_activation_host == host) g_activation_host = nullptr;
    for (size_t index = 0; index < kMaxAppTimers; ++index) {
        AppTimer &slot = host->app_timers[index];
        if (slot.in_use && slot.hwnd) KillTimer(slot.hwnd, kAppTimerIdBase + index);
        slot.in_use = false;
        slot.hwnd = nullptr;
    }
    /* Retire the audio pipeline: the session closes asynchronously on
     * Media Foundation worker threads (the event pump owns the refs),
     * so nothing here blocks. The cache download is cancelled. */
    audioReleaseSession(host, true);
    removeNotificationIcon(host);
    destroyNotificationIcon(host);
    if (host->tray_window) {
        DestroyWindow(host->tray_window);
        host->tray_window = nullptr;
    }
    /* Revoke the toast activator while COM is still initialized; toasts
     * already in Action Center outlive the host. */
    native_sdk_toast::shutdown(host->toasts);
    /* Free activations still queued for the loop window; nothing posts
     * new ones once the relay is detached. */
    if (loop_window) {
        MSG pending = {};
        while (PeekMessageW(&pending, loop_window, kToastActivationMessage, kToastActivationMessage, PM_REMOVE)) {
            delete reinterpret_cast<native_sdk_toast::Activation *>(pending.lParam);
        }
    }
    destroyAllWindows(host);
    destroyWindowIcons(host);
    gpuSurfaceDestroyFrameWakeTimer(host);
    if (loop_window) DestroyWindow(loop_window);
    const bool com_initialized = host->com_initialized;
    delete host;
    if (com_initialized) CoUninitialize();
}

void native_sdk_windows_run(Host *host, EventCallback callback, void *context) {
    if (!host) return;
    host->runtime_callback = callback;
    host->runtime_context = context;
    host->callback = dispatchEventToRuntime;
    host->callback_context = host;
    host->running = true;
    if (!host->windows.empty()) createNativeWindow(host, host->windows.begin()->second);
    WindowsEvent start = {};
    start.kind = kStart;
    start.window_id = 1;
    host->callback(host->callback_context, &start);
    emitAppearanceIfChanged(host, true);
    for (auto &entry : host->windows) {
        emit(host, entry.second, kResize);
        emit(host, entry.second, kWindowFrame);
    }
    MSG message = {};
    while (host->running && !host->window_drag_initialization_failed) {
        HANDLE handles[1] = {};
        const DWORD handle_count = host->gpu_frame_wake_timer ? 1 : 0;
        if (handle_count != 0) handles[0] = host->gpu_frame_wake_timer;
        const DWORD wait_result = MsgWaitForMultipleObjectsEx(
            handle_count, handles, INFINITE, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
        if (wait_result == WAIT_FAILED) break;
        if (handle_count != 0 && wait_result == WAIT_OBJECT_0) {
            gpuSurfaceDrainDueFrameEmissions(host);
            continue;
        }
        if (wait_result != WAIT_OBJECT_0 + handle_count) continue;
        const BOOL received = GetMessageW(&message, nullptr, 0, 0);
        if (received <= 0) break;
        TranslateMessage(&message);
        DispatchMessageW(&message);
        if (host->running) gpuSurfaceDrainDueFrameEmissions(host);
    }
    deliverShutdown(host);
}

void native_sdk_windows_stop(Host *host) {
    if (!host) return;
    host->running = false;
    PostQuitMessage(0);
}

/* Thread-safe wake: posts kWakeMessage to the loop window, which emits
 * the kWake event on the loop thread. Enqueue-only, as the wake contract
 * requires (PlatformServices.wake_fn): it takes no lock the loop thread
 * could be holding, so a thread the loop is joining can always finish
 * its wake. The host itself outlives every caller — the runtime fences
 * its wake paths before teardown. Returns 0 when nothing was posted (the
 * host is being destroyed, or the thread's queue is full). */
int native_sdk_windows_wake(Host *host) {
    if (!host) return 0;
    HWND target = host->loop_window.load(std::memory_order_acquire);
    return target && PostMessageW(target, kWakeMessage, 0, 0) ? 1 : 0;
}

/* Thread-safe frame request: posts kRequestFrameMessage to the loop
 * window, which emits one kFrame event on the loop thread — the
 * automation arrival watcher's wake, enqueue-only like
 * native_sdk_windows_wake. Requests coalesce while one is queued. */
int native_sdk_windows_request_frame(Host *host) {
    if (!host) return 0;
    if (host->frame_request_pending.exchange(true, std::memory_order_acq_rel)) return 1;
    HWND target = host->loop_window.load(std::memory_order_acquire);
    if (target && PostMessageW(target, kRequestFrameMessage, 0, 0)) return 1;
    host->frame_request_pending.store(false, std::memory_order_release);
    return 0;
}

/* Platform image decoder: WIC (Windows Imaging Component) handles PNG,
 * JPEG, and every other codec the OS ships — the framework bundles none.
 * Everything goes through the COM factory (format conversion included),
 * so no windowscodecs import library is needed; the CLSID/IID/pixel
 * format GUIDs are defined locally to avoid a uuid.lib dependency.
 * GUID_WICPixelFormat32bppRGBA is straight (non-premultiplied) alpha,
 * the layout the canvas image pipeline expects. */
static const GUID kNativeSdkCLSID_WICImagingFactory = {0xcacaf262, 0x9370, 0x4615, {0xa1, 0x3b, 0x9f, 0x55, 0x39, 0xda, 0x4c, 0x0a}};
static const GUID kNativeSdkIID_IWICImagingFactory = {0xec5ec8a9, 0xc395, 0x4314, {0x9c, 0x77, 0x54, 0xd7, 0xa9, 0x35, 0xff, 0x70}};
static const GUID kNativeSdkGUID_WICPixelFormat32bppRGBA = {0xf5c7ad2d, 0x6a8d, 0x43dd, {0xa7, 0xa8, 0xa2, 0x99, 0x35, 0x26, 0x1a, 0xe9}};
static constexpr size_t kNativeSdkMaxDecodedImageDimension = 8192;

/* The frame's EXIF orientation (tag 274: 1 = upright, 2-8 the mirrored
 * and quarter-turn layouts), or 1 when it carries none. WIC decoders hand
 * out the stored pixels and never apply it themselves. The query uses the
 * System.Photo.Orientation policy name rather than a container path such
 * as JPEG's /app1/ifd/{ushort=274}, so WIC looks the tag up wherever the
 * frame's container keeps it instead of in JPEG files only. */
static UINT nativeSdkWicImageOrientation(IWICBitmapFrameDecode *frame) {
    IWICMetadataQueryReader *reader = nullptr;
    if (FAILED(frame->GetMetadataQueryReader(&reader)) || !reader) return 1;
    PROPVARIANT value;
    PropVariantInit(&value);
    UINT orientation = 1;
    if (SUCCEEDED(reader->GetMetadataByName(L"System.Photo.Orientation", &value)) && value.vt == VT_UI2 && value.uiVal >= 1 && value.uiVal <= 8) {
        orientation = value.uiVal;
    }
    PropVariantClear(&value);
    reader->Release();
    return orientation;
}

/* The IWICBitmapFlipRotator options that turn an EXIF-oriented frame
 * upright (rotations are clockwise). The flip-rotator flips before it
 * rotates, so the two diagonal mirrors are a horizontal mirror followed
 * by a quarter turn: 5 (transpose) mirrors then turns 270 degrees, 7
 * (transverse) mirrors then turns 90 degrees. */
static WICBitmapTransformOptions nativeSdkWicOrientationTransform(UINT orientation) {
    switch (orientation) {
    case 2: return WICBitmapTransformFlipHorizontal;
    case 3: return WICBitmapTransformRotate180;
    case 4: return WICBitmapTransformFlipVertical;
    case 5: return static_cast<WICBitmapTransformOptions>(WICBitmapTransformRotate270 | WICBitmapTransformFlipHorizontal);
    case 6: return WICBitmapTransformRotate90;
    case 7: return static_cast<WICBitmapTransformOptions>(WICBitmapTransformRotate90 | WICBitmapTransformFlipHorizontal);
    case 8: return WICBitmapTransformRotate270;
    default: return WICBitmapTransformRotate0;
    }
}

int native_sdk_windows_decode_image(const uint8_t *bytes, size_t bytes_len, uint8_t *pixels, size_t pixels_len, size_t max_pixels, size_t *out_width, size_t *out_height) {
    if (out_width) *out_width = 0;
    if (out_height) *out_height = 0;
    if (!bytes || bytes_len == 0 || !pixels || bytes_len > UINT32_MAX || max_pixels == 0) return 0;

    HRESULT init = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    bool uninitialize = SUCCEEDED(init); // S_FALSE still pairs with CoUninitialize.
    int result = 0;

    IWICImagingFactory *factory = nullptr;
    IWICStream *stream = nullptr;
    IWICBitmapDecoder *decoder = nullptr;
    IWICBitmapFrameDecode *frame = nullptr;
    IWICBitmapScaler *scaler = nullptr;
    IWICBitmap *oriented_source = nullptr;
    IWICBitmapFlipRotator *flip_rotator = nullptr;
    IWICFormatConverter *converter = nullptr;
    do {
        if (FAILED(CoCreateInstance(kNativeSdkCLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, kNativeSdkIID_IWICImagingFactory, reinterpret_cast<void **>(&factory)))) break;
        if (FAILED(factory->CreateStream(&stream))) break;
        if (FAILED(stream->InitializeFromMemory(const_cast<BYTE *>(bytes), static_cast<DWORD>(bytes_len)))) break;
        if (FAILED(factory->CreateDecoderFromStream(stream, nullptr, WICDecodeMetadataCacheOnDemand, &decoder))) break;
        if (FAILED(decoder->GetFrame(0, &frame))) break;

        UINT frame_width = 0;
        UINT frame_height = 0;
        if (FAILED(frame->GetSize(&frame_width, &frame_height))) break;
        if (frame_width == 0 || frame_height == 0) break;
        /* Everything the caller sees is upright, as ImageIO's transformed
         * thumbnail is on Apple platforms: the fit and the reported size
         * use the upright axes, which a quarter-turn orientation (5-8)
         * swaps relative to the stored frame. */
        const UINT orientation = nativeSdkWicImageOrientation(frame);
        const bool transposed = orientation >= 5;
        size_t width = transposed ? frame_height : frame_width;
        size_t height = transposed ? frame_width : frame_height;
        double source_pixels = static_cast<double>(width) * static_cast<double>(height);
        if (source_pixels > static_cast<double>(max_pixels) || width > kNativeSdkMaxDecodedImageDimension || height > kNativeSdkMaxDecodedImageDimension) {
            double area_scale = sqrt(static_cast<double>(max_pixels) / source_pixels);
            double axis_scale = static_cast<double>(kNativeSdkMaxDecodedImageDimension) / static_cast<double>(std::max(width, height));
            double scale = std::min(1.0, std::min(area_scale, axis_scale));
            width = std::max<size_t>(1, static_cast<size_t>(floor(static_cast<double>(width) * scale)));
            height = std::max<size_t>(1, static_cast<size_t>(floor(static_cast<double>(height) * scale)));
            /* Shrink the longer side, both on a tie: the fit treats the
             * two axes alike, so fitting a transposed size transposes the
             * result (the GTK host relies on it). */
            while (width * height > max_pixels) {
                if (width > height) width -= 1;
                else if (height > width) height -= 1;
                else {
                    width -= 1;
                    height -= 1;
                }
            }
        }
        if (out_width) *out_width = width;
        if (out_height) *out_height = height;
        size_t byte_len = width * height * 4;
        if (pixels_len < byte_len) {
            result = -1;
            break;
        }

        if (FAILED(factory->CreateFormatConverter(&converter))) break;
        IWICBitmapSource *source_bitmap = frame;
        /* The scaler runs on the stored frame, before the flip/rotation. */
        const UINT scaled_width = static_cast<UINT>(transposed ? height : width);
        const UINT scaled_height = static_cast<UINT>(transposed ? width : height);
        if (scaled_width != frame_width || scaled_height != frame_height) {
            if (FAILED(factory->CreateBitmapScaler(&scaler))) break;
            if (FAILED(scaler->Initialize(frame, scaled_width, scaled_height, WICBitmapInterpolationModeFant))) break;
            source_bitmap = scaler;
        }
        if (orientation != 1) {
            /* The flip-rotator pulls pixels one at a time while codecs
             * produce scanlines, so over a decoder it decodes a scanline
             * per output pixel (n^2). WIC's documented remedy: buffer the
             * (already fitted) pixels in an IWICBitmap and transform that. */
            if (FAILED(factory->CreateBitmapFromSource(source_bitmap, WICBitmapCacheOnLoad, &oriented_source))) break;
            if (FAILED(factory->CreateBitmapFlipRotator(&flip_rotator))) break;
            if (FAILED(flip_rotator->Initialize(oriented_source, nativeSdkWicOrientationTransform(orientation)))) break;
            source_bitmap = flip_rotator;
        }
        if (FAILED(converter->Initialize(source_bitmap, kNativeSdkGUID_WICPixelFormat32bppRGBA, WICBitmapDitherTypeNone, nullptr, 0.0, WICBitmapPaletteTypeCustom))) break;
        if (FAILED(converter->CopyPixels(nullptr, static_cast<UINT>(width * 4), static_cast<UINT>(byte_len), pixels))) break;
        result = 1;
    } while (false);

    if (converter) converter->Release();
    if (flip_rotator) flip_rotator->Release();
    if (oriented_source) oriented_source->Release();
    if (scaler) scaler->Release();
    if (frame) frame->Release();
    if (decoder) decoder->Release();
    if (stream) stream->Release();
    if (factory) factory->Release();
    if (uninitialize) CoUninitialize();
    return result;
}

void native_sdk_windows_load_webview(Host *host, const char *source, size_t source_len, int source_kind, const char *asset_root, size_t asset_root_len, const char *asset_entry, size_t asset_entry_len, const char *asset_origin, size_t asset_origin_len, int spa_fallback) {
    (void)native_sdk_windows_load_window_webview(host, 1, source, source_len, source_kind, asset_root, asset_root_len, asset_entry, asset_entry_len, asset_origin, asset_origin_len, spa_fallback);
}

int native_sdk_windows_load_window_webview(Host *host, uint64_t window_id, const char *source, size_t source_len, int source_kind, const char *asset_root, size_t asset_root_len, const char *asset_entry, size_t asset_entry_len, const char *asset_origin, size_t asset_origin_len, int spa_fallback) {
    if (!host) return 0;
    auto window = host->windows.find(window_id);
    if (window == host->windows.end() || !window->second.hwnd) return 0;
    /* A child WebView cannot participate in UpdateLayeredWindow's
     * top-level alpha bitmap. Preserve a distinct return so the Zig
     * service reports UnsupportedWindowTransparency, not the generic
     * CreateFailed used for an absent window. */
    if (window->second.transparent) return -1;
#if !NATIVE_SDK_HAS_WEBVIEW2
    (void)spa_fallback;
    (void)source;
    (void)source_len;
    (void)source_kind;
    (void)asset_root;
    (void)asset_root_len;
    (void)asset_entry;
    (void)asset_entry_len;
    (void)asset_origin;
    (void)asset_origin_len;
    emit(host, window->second, kWindowFrame);
    return 1;
#else
    std::string key = webViewKey(window_id, "main");
    auto found = host->webviews.find(key);
    if (found == host->webviews.end()) {
        RECT rect = {};
        GetClientRect(window->second.hwnd, &rect);
        HWND hwnd = CreateWindowExW(
            0,
            L"STATIC",
            L"",
            WS_CHILD | WS_VISIBLE | WS_CLIPSIBLINGS | WS_CLIPCHILDREN,
            0,
            0,
            rect.right > rect.left ? rect.right - rect.left : webViewExtent(window->second.width),
            rect.bottom > rect.top ? rect.bottom - rect.top : webViewExtent(window->second.height),
            window->second.hwnd,
            nullptr,
            host->instance,
            nullptr);
        if (!hwnd) return 0;

        ChildWebView webview;
        webview.window_id = window_id;
        webview.engine_generation = host->next_engine_generation++;
        webview.hwnd = hwnd;
        webview.label = "main";
        webview.width = rect.right > rect.left ? (double)(rect.right - rect.left) : window->second.width;
        webview.height = rect.bottom > rect.top ? (double)(rect.bottom - rect.top) : window->second.height;
        webview.layer = 0;
        webview.creation_order = 0;
        webview.bridge_enabled = true;
        webview.window_drag_regions = window->second.window_drag_regions;
        webview.frame_explicit = false;
        webview.source_kind = source_kind;
        webview.source = slice(source, source_len);
        webview.url = source_kind == 1 ? webview.source : std::string();
        webview.asset_root = slice(asset_root, asset_root_len);
        webview.asset_entry = slice(asset_entry, asset_entry_len);
        webview.asset_origin = slice(asset_origin, asset_origin_len);
        webview.spa_fallback = spa_fallback != 0;
        host->webviews[key] = webview;
        found = host->webviews.find(key);
        if (FAILED(createChildWebView(host, key))) {
            DestroyWindow(hwnd);
            host->webviews.erase(key);
            return 0;
        }
        syncTopResizeStrip(host, window_id);
    }

    ChildWebView &webview = found->second;
    webview.source_kind = source_kind;
    webview.source = slice(source, source_len);
    webview.url = source_kind == 1 ? webview.source : std::string();
    webview.asset_root = slice(asset_root, asset_root_len);
    webview.asset_entry = slice(asset_entry, asset_entry_len);
    webview.asset_origin = slice(asset_origin, asset_origin_len);
    webview.spa_fallback = spa_fallback != 0;
    loadOrRelaunchChildWebView(host, key);
    emit(host, window->second, kWindowFrame);
    return 1;
#endif
}

void native_sdk_windows_set_bridge_callback(Host *host, BridgeCallback callback, void *context) {
    if (!host) return;
    host->bridge_callback = callback;
    host->bridge_context = context;
}

void native_sdk_windows_bridge_respond(Host *host, const char *response, size_t response_len) {
    native_sdk_windows_bridge_respond_window(host, 1, response, response_len);
}

void native_sdk_windows_bridge_respond_window(Host *host, uint64_t window_id, const char *response, size_t response_len) {
    native_sdk_windows_bridge_respond_webview(host, window_id, "main", 4, response, response_len);
}

void native_sdk_windows_bridge_respond_webview(Host *host, uint64_t window_id, const char *webview_label, size_t webview_label_len, const char *response, size_t response_len) {
#if NATIVE_SDK_HAS_WEBVIEW2
    if (!host) return;
    std::string label = slice(webview_label, webview_label_len);
    auto found = host->webviews.find(webViewKey(window_id, label));
    if (found == host->webviews.end() || !found->second.webview) return;
    std::string response_string = response && response_len > 0 ? slice(response, response_len) : std::string("{}");
    std::string script = "window.zero&&window.zero._complete(" + response_string + ");";
    std::wstring script_wide = widen(script);
    found->second.webview->ExecuteScript(script_wide.c_str(), nullptr);
#else
    (void)host;
    (void)window_id;
    (void)webview_label;
    (void)webview_label_len;
    (void)response;
    (void)response_len;
#endif
}

void native_sdk_windows_emit_window_event(Host *host, uint64_t window_id, const char *name, size_t name_len, const char *detail_json, size_t detail_json_len) {
#if NATIVE_SDK_HAS_WEBVIEW2
    if (!host) return;
    std::string event_name = slice(name, name_len);
    if (event_name.empty()) return;
    std::string detail = detail_json && detail_json_len > 0 ? slice(detail_json, detail_json_len) : std::string("null");
    std::string script = "(function(){var name=" + jsonStringLiteral(event_name) + ";var detail=" + detail + ";if(window.zero&&window.zero._emit){window.zero._emit(name,detail);return;}window.dispatchEvent(new CustomEvent('native-sdk:'+name,{detail:detail}));})();";
    std::wstring script_wide = widen(script);
    for (auto &entry : host->webviews) {
        ChildWebView &webview = entry.second;
        if (webview.window_id != window_id || !webview.bridge_enabled || !webview.webview) continue;
        if ((event_name == "webview:navigate" || event_name == "webview:new-window") && webview.label != "main") continue;
        webview.webview->ExecuteScript(script_wide.c_str(), nullptr);
    }
#else
    (void)host;
    (void)window_id;
    (void)name;
    (void)name_len;
    (void)detail_json;
    (void)detail_json_len;
#endif
}

void native_sdk_windows_set_webview_security(Host *host, const native_sdk_webview_policy_t *views, size_t count) {
    host->webview_policies = { views, count };
}

void native_sdk_windows_set_security_policy(Host *host, const char *allowed_origins, size_t allowed_origins_len, const char *external_urls, size_t external_urls_len, int external_action) {
    if (!host) return;
    host->allowed_origins = parseNewlineList(allowed_origins, allowed_origins_len);
    host->allowed_external_urls = parseNewlineList(external_urls, external_urls_len);
    host->external_link_action = external_action;
}

int native_sdk_windows_set_menus(Host *host, const char *const *menu_titles, const size_t *menu_title_lens, size_t menu_count, const uint32_t *item_menu_indices, const char *const *item_labels, const size_t *item_label_lens, const char *const *item_commands, const size_t *item_command_lens, const char *const *item_keys, const size_t *item_key_lens, const uint32_t *item_modifiers, const int *item_separators, const int *item_enabled, const int *item_checked, size_t item_count) {
    if (!host) return 0;
    /* Menus may be configured after a runtime alpha window exists.
     * Refuse the whole update before mutating the live menu model; an
     * HMENU cannot be represented by that window's layered bitmap. */
    if (menu_count > 0) {
        for (const auto &entry : host->windows) {
            if (entry.second.transparent) return 0;
        }
    }
    host->menus.clear();
    host->menu_commands.clear();

    if (menu_count > 0 && (!menu_titles || !menu_title_lens)) return 0;
    host->menus.reserve(menu_count);
    for (size_t index = 0; index < menu_count; ++index) {
        Menu menu;
        menu.title = slice(menu_titles[index], menu_title_lens[index]);
        host->menus.push_back(menu);
    }

    if (item_count > 0 && (!item_menu_indices || !item_labels || !item_label_lens || !item_commands || !item_command_lens || !item_keys || !item_key_lens || !item_modifiers || !item_separators || !item_enabled || !item_checked)) return 0;
    uint32_t next_command_id = kMenuCommandBase;
    for (size_t index = 0; index < item_count; ++index) {
        uint32_t menu_index = item_menu_indices[index];
        if (menu_index >= host->menus.size()) continue;
        MenuItem item;
        item.label = slice(item_labels[index], item_label_lens[index]);
        item.command = slice(item_commands[index], item_command_lens[index]);
        item.key = slice(item_keys[index], item_key_lens[index]);
        for (char &ch : item.key) {
            if (ch >= 'A' && ch <= 'Z') ch = static_cast<char>(ch - 'A' + 'a');
        }
        item.modifiers = item_modifiers[index];
        item.separator = item_separators[index] != 0;
        item.enabled = item_enabled[index] != 0;
        item.checked = item_checked[index] != 0;
        if (!item.separator && !item.command.empty()) {
            item.command_id = next_command_id++;
            host->menu_commands[item.command_id] = item.command;
        }
        host->menus[menu_index].items.push_back(item);
    }

    for (auto &entry : host->windows) {
        if (entry.second.hwnd) applyMenusToWindow(host, entry.second);
    }
    return 1;
}

void native_sdk_windows_set_shortcuts(Host *host, const char *const *ids, const size_t *id_lens, const char *const *keys, const size_t *key_lens, const uint32_t *modifiers, size_t count) {
    if (!host) return;
    host->shortcuts.clear();
    if (!ids || !id_lens || !keys || !key_lens || !modifiers) return;
    const size_t limit = count < kMaxShortcuts ? count : kMaxShortcuts;
    for (size_t i = 0; i < limit; ++i) {
        if (!ids[i] || !keys[i] || id_lens[i] == 0 || key_lens[i] == 0) continue;
        Shortcut shortcut;
        shortcut.id = slice(ids[i], id_lens[i]);
        shortcut.key = slice(keys[i], key_lens[i]);
        for (char &ch : shortcut.key) {
            if (ch >= 'A' && ch <= 'Z') ch = static_cast<char>(ch - 'A' + 'a');
        }
        shortcut.modifiers = modifiers[i];
        host->shortcuts.push_back(shortcut);
    }
}

int native_sdk_windows_create_window(Host *host, uint64_t window_id, const char *window_title, size_t window_title_len, const char *window_label, size_t window_label_len, double x, double y, double width, double height, int restore_frame, int initial_placement, int restore_policy, int resizable, int titlebar_style, double min_width, double min_height, int show_policy, uint32_t window_flags) {
    (void)restore_frame;
    if (!host || host->windows.find(window_id) != host->windows.end()) return 0;
    Window window;
    window.id = window_id;
    window.title = slice(window_title, window_title_len);
    window.label = slice(window_label, window_label_len);
    window.x = x;
    window.y = y;
    window.width = width;
    window.height = height;
    window.resizable = resizable != 0;
    window.titlebar_style = titlebar_style;
    window.min_width = min_width;
    window.min_height = min_height;
    window.transparent = (window_flags & (1u << 0)) != 0;
    window.always_on_top = (window_flags & (1u << 1)) != 0;
    window.click_through = (window_flags & (1u << 2)) != 0;
    window.activate_on_show = (window_flags & (1u << 3)) == 0;
    window.window_drag_regions = (window_flags & (1u << 5)) != 0;
    window.initial_maximized = (window_flags & (1u << 6)) != 0;
    window.initial_placement = initial_placement;
    window.restore_policy = restore_policy;
    window.show_on_first_present = show_policy == 1;
    window.policy_hidden = show_policy == 2;
    /* Register BEFORE creating: createNativeWindow's post-create frame
     * pass (hidden titlebar styles) resolves the window through the map
     * by HWND, so the stored entry must be the one it mutates. */
    Window &stored = host->windows[window_id];
    stored = window;
    if (!createNativeWindow(host, stored)) {
        host->windows.erase(window_id);
        return 0;
    }
    return 1;
}

void native_sdk_windows_start_timer(Host *host, uint64_t timer_id, uint64_t interval_ns, int repeats) {
    if (!host) return;
    native_sdk_windows_cancel_timer(host, timer_id);
    HWND hwnd = loopWindow(host);
    if (!hwnd) return;
    AppTimer *slot = nullptr;
    UINT_PTR win32_id = 0;
    for (size_t index = 0; index < kMaxAppTimers; ++index) {
        if (!host->app_timers[index].in_use) {
            slot = &host->app_timers[index];
            win32_id = kAppTimerIdBase + index;
            break;
        }
    }
    if (!slot) return;
    UINT interval_ms = (UINT)(interval_ns / 1000000ull);
    if (interval_ms == 0) interval_ms = 1;
    slot->id = timer_id;
    slot->hwnd = hwnd;
    slot->repeats = repeats != 0;
    slot->in_use = true;
    SetTimer(hwnd, win32_id, interval_ms, nullptr);
}

void native_sdk_windows_cancel_timer(Host *host, uint64_t timer_id) {
    if (!host) return;
    for (size_t index = 0; index < kMaxAppTimers; ++index) {
        AppTimer &slot = host->app_timers[index];
        if (slot.in_use && slot.id == timer_id) {
            if (slot.hwnd) KillTimer(slot.hwnd, kAppTimerIdBase + index);
            slot.in_use = false;
            slot.hwnd = nullptr;
        }
    }
}

int native_sdk_windows_window_drag_failed(Host *host) {
    return host && host->window_drag_initialization_failed ? 1 : 0;
}

int native_sdk_windows_start_window_drag(Host *host, uint64_t window_id) {
    if (!host) return 0;
    auto found = host->windows.find(window_id);
    if (found == host->windows.end() || !found->second.hwnd) return 0;
    /* An interactive move needs a live pointer press on one of the
     * window's canvas views. Without one (synthetic automation input, or
     * a drag request outside any pointer gesture) succeed as a no-op —
     * only an unknown window is an error, matching the other hosts. */
    NativeView *pressed = nullptr;
    for (auto &entry : host->native_views) {
        NativeView &view = entry.second;
        if (view.window_id == window_id && view.kind == kViewGpuSurface && view.gpu_pointer_down) {
            pressed = &view;
            break;
        }
    }
    if (!pressed) return 1;
    /* Hand the press to the system move loop: release the canvas capture
     * (its WM_CAPTURECHANGED emits pointer_cancel, closing the gesture
     * for the runtime) and post the caption-drag that begins the move.
     * Posted, not sent: the move loop is modal and must not run inside
     * this call. */
    ReleaseCapture();
    PostMessageW(found->second.hwnd, WM_NCLBUTTONDOWN, HTCAPTION, 0);
    return 1;
}

/* Replace a canvas view's window-drag mirror (runtime push after layout
 * installs whose regions changed). Rects arrive flat as x,y,w,h in the
 * view's logical coordinates; exclusions mark the press-claiming
 * carve-outs. WM_NCHITTEST on hidden-titlebar windows consults the
 * mirror to answer HTCAPTION. */
int native_sdk_windows_set_window_drag_regions(Host *host, uint64_t window_id, const char *label, size_t label_len, const double *rects, const int *exclusions, size_t count) {
    if (!host || label_len == 0) return 0;
    auto found = host->native_views.find(nativeViewKey(window_id, slice(label, label_len)));
    if (found == host->native_views.end() || found->second.kind != kViewGpuSurface) return 0;
    found->second.drag_regions.clear();
    if (!rects || !exclusions) return 1;
    found->second.drag_regions.reserve(count);
    for (size_t index = 0; index < count; ++index) {
        DragRegionRect rect;
        rect.x = rects[index * 4 + 0];
        rect.y = rects[index * 4 + 1];
        rect.width = rects[index * 4 + 2];
        rect.height = rects[index * 4 + 3];
        rect.exclusion = exclusions[index] != 0;
        found->second.drag_regions.push_back(rect);
    }
    return 1;
}

/* Chrome overlay geometry for hidden-titlebar windows, logical points:
 * the caption-button band's depth on top, the min/max/close cluster's
 * extent from the trailing (right) edge, and the cluster's frame in
 * content coordinates. The live rects come from WM_GETTITLEBARINFOEX —
 * the same layout the DWM draws from — so maximize (the cluster shifts
 * inward with the parked borders) and per-monitor dpi report true
 * values on every poll; the runtime re-polls on resize events, which
 * maximize/restore transitions emit. Standard-titlebar windows and
 * minimized windows (whose rects describe the taskbar miniature, not
 * content) report all zero, like macOS reports zero in fullscreen. */
int native_sdk_windows_window_chrome(Host *host, uint64_t window_id, double *top, double *left, double *bottom, double *right, double *buttons_x, double *buttons_y, double *buttons_width, double *buttons_height) {
    *top = 0;
    *left = 0;
    *bottom = 0;
    *right = 0;
    *buttons_x = 0;
    *buttons_y = 0;
    *buttons_width = 0;
    *buttons_height = 0;
    if (!host) return 0;
    auto found = host->windows.find(window_id);
    if (found == host->windows.end() || !found->second.hwnd) return 0;
    Window &window = found->second;
    if (!windowUsesHiddenTitlebar(window) || IsIconic(window.hwnd)) return 1;
    const double scale = gpuSurfaceScale(window.hwnd);
    if (scale <= 0) return 1;
    RECT cluster = {};
    if (captionButtonsClientRect(window.hwnd, &cluster)) {
        RECT client = {};
        GetClientRect(window.hwnd, &client);
        *top = (double)cluster.bottom / scale;
        *right = (double)(client.right - cluster.left) / scale;
        *buttons_x = (double)cluster.left / scale;
        *buttons_y = (double)cluster.top / scale;
        *buttons_width = (double)(cluster.right - cluster.left) / scale;
        *buttons_height = (double)(cluster.bottom - cluster.top) / scale;
    } else {
        /* No live rects yet (pre-show poll): the band metric still
         * gives the header an honest height to layout against. */
        *top = (double)hiddenCaptionBandHeight(window.hwnd) / scale;
    }
    return 1;
}

int native_sdk_windows_focus_window(Host *host, uint64_t window_id) {
    if (!host) return 0;
    auto found = host->windows.find(window_id);
    if (found == host->windows.end() || !found->second.hwnd) return 0;
    found->second.policy_hidden = false;
    if (!found->second.shown) {
        ShowWindow(found->second.hwnd, activatingShowCommand(found->second.hwnd));
        found->second.shown = true;
    }
    found->second.deferred_show_started_ms = 0;
    const HWND hwnd = found->second.hwnd;
    if (IsIconic(hwnd)) ShowWindow(hwnd, SW_RESTORE);
    SetForegroundWindow(hwnd);
    SetFocus(hwnd);
    return 1;
}

int native_sdk_windows_close_window(Host *host, uint64_t window_id) {
    if (!host) return 0;
    auto found = host->windows.find(window_id);
    if (found == host->windows.end() || !found->second.hwnd) return 0;
    destroyNativeViewsForWindow(host, window_id);
    destroyChildWebViewsForWindow(host, window_id);
    DestroyWindow(found->second.hwnd);
    return 1;
}

/* The real OS minimize verb, for app-drawn window controls (a chromeless
 * window has no caption buttons): the window animates to the taskbar
 * exactly like the system minimize button. */
int native_sdk_windows_minimize_window(Host *host, uint64_t window_id) {
    if (!host) return 0;
    auto found = host->windows.find(window_id);
    if (found == host->windows.end() || !found->second.hwnd) return 0;
    ShowWindow(found->second.hwnd, SW_MINIMIZE);
    return 1;
}

/* Maximize and restore-from-maximized for app-drawn window controls.
 * Returns 1 on success, 0 for an unknown or destroyed window, -1 when the
 * window is not resizable (the system offers it no maximize either), and
 * -2 when it is not on the glass: SW_MAXIMIZE and SW_RESTORE both show a
 * hidden window, which would bypass the policy-hidden and deferred-show
 * bookkeeping. The state change reaches the runtime through WM_SIZE. */
int native_sdk_windows_maximize_window(Host *host, uint64_t window_id) {
    if (!host) return 0;
    auto found = host->windows.find(window_id);
    if (found == host->windows.end() || !found->second.hwnd) return 0;
    if (!found->second.resizable) return -1;
    if (!IsWindowVisible(found->second.hwnd)) return -2;
    ShowWindow(found->second.hwnd, SW_MAXIMIZE);
    return 1;
}

int native_sdk_windows_unmaximize_window(Host *host, uint64_t window_id) {
    if (!host) return 0;
    auto found = host->windows.find(window_id);
    if (found == host->windows.end() || !found->second.hwnd) return 0;
    if (!IsZoomed(found->second.hwnd)) return 1;
    if (!IsWindowVisible(found->second.hwnd)) return -2;
    ShowWindow(found->second.hwnd, SW_RESTORE);
    return 1;
}

/* window_placement_fn: the window's cached placement (see
 * WindowPlacementCache for the units). Answers after the native window is
 * destroyed too; returns 0 only for a window this host never created (or
 * whose creation has not run yet). */
int native_sdk_windows_window_placement(Host *host, uint64_t window_id, double *x, double *y, double *width, double *height, int *maximized) {
    if (!host || !x || !y || !width || !height || !maximized) return 0;
    auto found = host->windows.find(window_id);
    if (found == host->windows.end() || !found->second.placement.valid) return 0;
    const WindowPlacementCache &placement = found->second.placement;
    *x = placement.x;
    *y = placement.y;
    *width = placement.width;
    *height = placement.height;
    *maximized = placement.maximized ? 1 : 0;
    return 1;
}

/* The window's live frame as its frame events report it (see Window::x),
 * for the info create_window returns: a window that opened maximized
 * reports its maximized frame and state before its first WM_SIZE event. */
int native_sdk_windows_window_frame(Host *host, uint64_t window_id, double *x, double *y, double *width, double *height, double *scale, int *maximized) {
    if (!host || !x || !y || !width || !height || !scale || !maximized) return 0;
    auto found = host->windows.find(window_id);
    if (found == host->windows.end()) return 0;
    Window &window = found->second;
    refreshLiveGeometry(window);
    *x = window.x;
    *y = window.y;
    *width = window.width;
    *height = window.height;
    *scale = window.scale;
    *maximized = (window.hwnd ? IsZoomed(window.hwnd) != FALSE : window.maximized) ? 1 : 0;
    return 1;
}

/* The user-close request: post the same WM_CLOSE the caption close button
 * and Alt+F4 produce, so the WM_CLOSE handler applies close_policy.
 * native_sdk_windows_close_window stays the app's unconditional close.
 * Posting keeps the close out of the runtime call that requested it.
 * Returns 1 when posted, 0 for an unknown or destroyed window, -1 when
 * the post fails. */
int native_sdk_windows_request_close_window(Host *host, uint64_t window_id) {
    if (!host) return 0;
    auto found = host->windows.find(window_id);
    if (found == host->windows.end() || !found->second.hwnd) return 0;
    return PostMessageW(found->second.hwnd, WM_CLOSE, 0, 0) ? 1 : -1;
}

int native_sdk_windows_hide_window(Host *host, uint64_t window_id) {
    if (!host) return 0;
    auto found = host->windows.find(window_id);
    if (found == host->windows.end() || !found->second.hwnd) return 0;
    found->second.policy_hidden = true;
    found->second.shown = false;
    ShowWindow(found->second.hwnd, SW_HIDE);
    emit(host, found->second, kWindowFrame);
    return 1;
}

/* The show verb: bring the window back to the glass and foreground it —
 * the counterpart to a close_policy hide (and the tray-menu "Open"
 * consequence). Restores a minimized window on the way. */
int native_sdk_windows_show_window(Host *host, uint64_t window_id) {
    if (!host) return 0;
    auto found = host->windows.find(window_id);
    if (found == host->windows.end() || !found->second.hwnd) return 0;
    found->second.policy_hidden = false;
    if (found->second.activate_on_show) {
        ShowWindow(found->second.hwnd, IsIconic(found->second.hwnd) ? SW_RESTORE : activatingShowCommand(found->second.hwnd));
        SetForegroundWindow(found->second.hwnd);
        SetFocus(found->second.hwnd);
    } else {
        ShowWindow(found->second.hwnd, passiveShowCommand(found->second.hwnd));
    }
    found->second.shown = true;
    found->second.deferred_show_started_ms = 0;
    /* Re-show returns full frame cadence without dropping a beat, the
     * same supersede the top-level WM_SIZE handler runs on restore:
     * SW_SHOW on a same-size window dispatches no WM_SIZE, so a
     * heartbeat-paced emission parked up to a second out on a child
     * surface's one-shot timer is re-armed here at the frame-grid
     * delay (policy_hidden just cleared, so the scheduler paces on the
     * grid again; SetTimer with the same id replaces the pending
     * timer). */
    for (auto &view_entry : host->native_views) {
        NativeView &surface = view_entry.second;
        if (surface.kind != kViewGpuSurface || !surface.hwnd || !surface.gpu_emission_scheduled) continue;
        if (surface.window_id != window_id) continue;
        surface.gpu_emission_scheduled = false;
        gpuSurfaceScheduleFrameEmission(host, surface);
    }
    emit(host, found->second, kWindowFrame);
    return 1;
}

/* What the user's close affordance does: 0 = quit (destroy; the
 * default), 1 = hide (SW_HIDE and keep running). Applied right after
 * create — close handling is host window state for the window's life. */
int native_sdk_windows_set_window_close_policy(Host *host, uint64_t window_id, int close_policy) {
    if (!host) return 0;
    auto found = host->windows.find(window_id);
    if (found == host->windows.end()) return 0;
    found->second.close_policy = close_policy;
    return 1;
}

int native_sdk_windows_create_view(Host *host, uint64_t window_id, const char *label, size_t label_len, int kind, int gpu_backend_request, const char *parent, size_t parent_len, double x, double y, double width, double height, int layer, int visible, int enabled, const char *role, size_t role_len, const char *accessibility_label, size_t accessibility_label_len, const char *text, size_t text_len, const char *command, size_t command_len) {
    if (!host || label_len == 0 || !isSupportedNativeViewKind(kind) || !validNativeViewFrame(x, y, width, height)) return 0;
    if (kind == kViewGpuSurface && gpu_backend_request != kGpuBackendRequestAccelerated &&
        gpu_backend_request != kGpuBackendRequestSoftware) return 0;
    auto window = host->windows.find(window_id);
    if (window == host->windows.end() || !window->second.hwnd) return 0;
    /* UpdateLayeredWindow owns the complete top-level bitmap and cannot
     * redirect ordinary child HWNDs into it. Canvas surfaces are composed
     * explicitly by presentTransparentWindow; reject every other native
     * kind instead of accepting content Windows would leave invisible. */
    if (window->second.transparent && kind != kViewGpuSurface) return 0;

    std::string label_string = slice(label, label_len);
    std::string key = nativeViewKey(window_id, label_string);
    if (host->native_views.find(key) != host->native_views.end()) return 0;

    std::string parent_string = slice(parent, parent_len);
    if (!parent_string.empty()) {
        auto parent_view = host->native_views.find(nativeViewKey(window_id, parent_string));
        if (parent_view == host->native_views.end() || !parent_view->second.hwnd || !isNativeContainerKind(parent_view->second.kind)) return 0;
    }

    NativeView view;
    view.window_id = window_id;
    view.label = label_string;
    view.parent = parent_string;
    view.role = slice(role, role_len);
    view.accessibility_label = slice(accessibility_label, accessibility_label_len);
    view.text = slice(text, text_len);
    view.command = slice(command, command_len);
    view.x = x;
    view.y = y;
    view.width = width;
    view.height = height;
    view.kind = kind;
    view.layer = layer;
    view.creation_order = host->next_child_order++;
    view.visible = visible != 0;
    view.enabled = enabled != 0;
    view.explicit_text = text_len > 0;
    view.gpu_backend_request = kind == kViewGpuSurface ? gpu_backend_request : kGpuBackendRequestAccelerated;

    const std::string display_text = nativeViewDisplayText(view);
    std::wstring wide_text = widen(display_text);
    std::wstring class_name;
    DWORD style = WS_CHILD | WS_CLIPSIBLINGS;
    DWORD ex_style = 0;
    switch (kind) {
        case kViewToolbar:
        case kViewTitlebarAccessory:
        case kViewSidebar:
        case kViewStatusbar:
        case kViewSplit:
        case kViewStack:
        case kViewSpacer:
            class_name = L"STATIC";
            style |= WS_CLIPCHILDREN | SS_GRAYRECT;
            wide_text.clear();
            break;
        case kViewButton:
            class_name = L"BUTTON";
            style |= BS_PUSHBUTTON | WS_TABSTOP;
            break;
        case kViewIconButton:
            class_name = L"BUTTON";
            style |= BS_PUSHBUTTON | WS_TABSTOP | BS_CENTER | BS_VCENTER;
            break;
        case kViewListItem:
            class_name = L"BUTTON";
            style |= BS_PUSHBUTTON | BS_LEFT | BS_VCENTER | WS_TABSTOP;
            break;
        case kViewCheckbox:
            class_name = L"BUTTON";
            style |= BS_AUTOCHECKBOX | WS_TABSTOP;
            break;
        case kViewToggle:
            class_name = L"BUTTON";
            style |= BS_AUTOCHECKBOX | BS_PUSHLIKE | WS_TABSTOP;
            break;
        case kViewSegmentedControl:
            class_name = WC_TABCONTROLW;
            style |= TCS_BUTTONS | TCS_FIXEDWIDTH | WS_TABSTOP;
            wide_text.clear();
            break;
        case kViewTextField:
        case kViewSearchField:
            class_name = L"EDIT";
            style |= ES_AUTOHSCROLL | WS_TABSTOP | WS_BORDER;
            wide_text.clear();
            ex_style = WS_EX_CLIENTEDGE;
            break;
        case kViewLabel:
            class_name = L"STATIC";
            style |= SS_LEFT | SS_ENDELLIPSIS;
            break;
        case kViewProgressIndicator:
            class_name = PROGRESS_CLASSW;
            style |= PBS_MARQUEE;
            wide_text.clear();
            break;
        case kViewGpuSurface:
            class_name = gpuSurfaceClassName(host);
            style |= WS_TABSTOP;
            wide_text.clear();
            break;
        default:
            return 0;
    }
    if (view.visible) style |= WS_VISIBLE;

    const double scale = nativeViewFrameScale(host, view);
    RECT frame = nativeViewPhysicalFrame(host, view, scale);
    HWND hwnd = CreateWindowExW(
        ex_style,
        class_name.c_str(),
        wide_text.c_str(),
        style,
        frame.left,
        frame.top,
        frame.right - frame.left,
        frame.bottom - frame.top,
        window->second.hwnd,
        nullptr,
        host->instance,
        nullptr);
    if (!hwnd) return 0;

    view.hwnd = hwnd;
    if (view.kind == kViewGpuSurface &&
        view.gpu_backend_request != kGpuBackendRequestSoftware &&
        host->gpu_renderer && !window->second.transparent) {
        view.gpu_surface = host->gpu_renderer->createSurface(hwnd);
    }
    applyNativeViewState(view, true, display_text);
    if (view.kind == kViewProgressIndicator) {
        SendMessageW(view.hwnd, PBM_SETMARQUEE, TRUE, 30);
    }
    host->native_views[key] = view;
    reorderWindowChildren(host, window_id);
    if (kind == kViewGpuSurface) {
        /* The class WndProc resolves the host through GWLP_USERDATA; set it
         * before the placeholder pump starts ticking so the first WM_TIMER
         * can already arm frame-event emissions (the pump retires itself
         * after the first present; see the frame-scheduler comments). */
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(host));
        SetTimer(hwnd, kGpuFrameTimerId, 16, nullptr);
        if (window->second.activate_on_show) SetFocus(hwnd);
    }
    return 1;
}

int native_sdk_windows_request_gpu_surface_frame(Host *host, uint64_t window_id, const char *label, size_t label_len) {
    if (!host || label_len == 0) return 0;
    auto found = host->native_views.find(nativeViewKey(window_id, slice(label, label_len)));
    if (found == host->native_views.end() || found->second.kind != kViewGpuSurface || !found->second.hwnd) return 0;
    /* A runtime frame request is a producer on the surface's single
     * frame-event scheduler: repaint retained content and arm the next
     * grid-paced emission (folding into one already in flight). */
    InvalidateRect(found->second.hwnd, nullptr, FALSE);
    gpuSurfaceScheduleFrameEmission(host, found->second);
    return 1;
}

/* Input was dispatched to the surface (real or automation-synthesized —
 * automation input never passes through this host's window procedures):
 * the responding frame must not wait out the minimized heartbeat. The
 * one-shot flag covers the frame request arriving during the input
 * dispatch; a parked heartbeat timer is superseded by re-arming at the
 * grid delay (SetTimer with the same id replaces the pending timer). */
int native_sdk_windows_note_gpu_surface_input(Host *host, uint64_t window_id, const char *label, size_t label_len) {
    if (!host || label_len == 0) return 0;
    auto found = host->native_views.find(nativeViewKey(window_id, slice(label, label_len)));
    if (found == host->native_views.end() || found->second.kind != kViewGpuSurface || !found->second.hwnd) return 0;
    NativeView &view = found->second;
    view.gpu_prompt_frame_pending = true;
    if (view.gpu_emission_scheduled) {
        view.gpu_emission_scheduled = false;
        gpuSurfaceScheduleFrameEmission(host, view);
    }
    return 1;
}

/* Queue the app context menu for presentation. Called on the loop
 * thread mid event dispatch (the runtime asks from inside its input
 * handling), so the request is copied out of the caller's borrowed
 * memory and presentation defers to a fresh loop turn via PostMessageW —
 * the same two-step the macOS host performs (its dispatch_async before
 * popUpMenuPositioningItem). The window procedure's
 * kShowContextMenuMessage case runs showAppContextMenu, whose
 * TrackPopupMenu blocks in its own modal loop and whose selection (or
 * dismissal) emits the kContextMenuAction event carrying `token`. */
int native_sdk_windows_show_context_menu(Host *host, uint64_t window_id, const char *label, size_t label_len, double x, double y, uint64_t token, const WindowsContextMenuItem *items, size_t count) {
    if (!host || !items || count == 0) return 0;
    auto found = host->windows.find(window_id);
    if (found == host->windows.end() || !found->second.hwnd) return 0;
    PendingContextMenu pending;
    pending.active = true;
    pending.window_id = window_id;
    pending.view_label = slice(label, label_len);
    pending.x = x;
    pending.y = y;
    pending.token = token;
    pending.items.reserve(count);
    for (size_t index = 0; index < count; index++) {
        PendingContextMenu::Item item;
        item.id = items[index].item_id;
        item.label = slice(items[index].label, items[index].label_len);
        item.enabled = items[index].enabled != 0;
        item.separator = items[index].separator != 0;
        pending.items.push_back(std::move(item));
    }
    host->context_menu = std::move(pending);
    PostMessageW(found->second.hwnd, kShowContextMenuMessage, 0, 0);
    return 1;
}

int native_sdk_windows_present_gpu_surface_packet_binary(Host *host, uint64_t window_id, const char *label, size_t label_len, double surface_width, double surface_height, double scale, uint8_t clear_r, uint8_t clear_g, uint8_t clear_b, uint8_t clear_a, int requires_render, size_t command_count, size_t unsupported_command_count, int representable, const uint8_t *packet, size_t packet_len) {
    if (!host || label_len == 0) return -1;
    auto found = host->native_views.find(nativeViewKey(window_id, slice(label, label_len)));
    if (found == host->native_views.end() || found->second.kind != kViewGpuSurface || !found->second.hwnd) return -1;
    NativeView &view = found->second;
    if (view.gpu_backend_request == kGpuBackendRequestSoftware) return 0;
    auto owner = host->windows.find(view.window_id);
    /* WS_EX_LAYERED top-level windows are presented as one alpha bitmap;
     * Windows does not redirect child HWNDs into that bitmap. Preserve
     * exact alpha semantics through the existing pixel compositor. */
    if (owner != host->windows.end() && owner->second.transparent) return 0;
    if (!view.gpu_surface && host->gpu_renderer) view.gpu_surface = host->gpu_renderer->createSurface(view.hwnd);
    if (!view.gpu_surface) return 0;

    WindowsGpuPacketPresent request;
    request.surface_width = surface_width;
    request.surface_height = surface_height;
    request.scale = scale;
    request.clear_rgba[0] = clear_r;
    request.clear_rgba[1] = clear_g;
    request.clear_rgba[2] = clear_b;
    request.clear_rgba[3] = clear_a;
    request.requires_render = requires_render != 0;
    request.command_count = command_count;
    request.unsupported_command_count = unsupported_command_count;
    request.representable = representable != 0;
    request.packet = packet;
    request.packet_len = packet_len;
    WindowsGpuPresentInfo info;
    const int result = view.gpu_surface->present(request, &info);
    if (result != 1) return result;
    view.gpu_backend = 1;
    view.gpu_packet_decode_ns = info.decode_ns;
    view.gpu_packet_draw_ns = info.draw_ns;

    if (info.did_render) {
        /* The GPU target is now the sole glass baseline. Retire any old
         * software fallback buffer so device loss cannot repaint stale
         * pixels while the runtime is arranging a full resync. */
        view.gpu_bgra.clear();
        view.gpu_buf_width = 0;
        view.gpu_buf_height = 0;
        if (info.nonblank) {
            view.gpu_nonblank = 1;
            view.gpu_sample_color = info.sample_color;
        }
        if (owner != host->windows.end()) {
            syncHiddenCaptionColorFromPacket(
                host, owner->second, view, info, request.surface_width, request.surface_height);
        }
        if (info.dirty_rect_count == 0) {
            InvalidateRect(view.hwnd, nullptr, FALSE);
        } else {
            for (size_t index = 0; index < info.dirty_rect_count; ++index) {
                InvalidateRect(view.hwnd, &info.dirty_rects[index], FALSE);
            }
        }
    }

    const bool first_present = !view.gpu_presented;
    view.gpu_presented = true;
    if (owner != host->windows.end() && !owner->second.shown) showWindowImplicit(owner->second);
    if (first_present) view.gpu_prompt_frame_pending = true;
    gpuSurfaceScheduleFrameEmission(host, view);
    return 1;
}

int native_sdk_windows_upload_gpu_surface_image(Host *host, uint64_t id, size_t width, size_t height, const uint8_t *rgba8, size_t rgba8_len) {
    if (!host || width > UINT32_MAX || height > UINT32_MAX) return -1;
    /* Zero means the packet service is unavailable, matching the present
     * ABI. The Zig seam turns that into UnsupportedService so image-bearing
     * frames take the same CPU fallback as shape-only frames. */
    if (!host->gpu_renderer) return 0;
    return host->gpu_renderer->uploadImage(id, static_cast<uint32_t>(width), static_cast<uint32_t>(height), rgba8, rgba8_len) ? 1 : -1;
}

int native_sdk_windows_remove_gpu_surface_image(Host *host, uint64_t id) {
    if (!host || !host->gpu_renderer) return 0;
    return host->gpu_renderer->removeImage(id) ? 1 : 0;
}

int native_sdk_windows_register_gpu_surface_font(Host *host, uint64_t id, const uint8_t *ttf, size_t ttf_len, uint64_t *token) {
    if (!host) return -1;
    if (!host->gpu_renderer) return 0;
    if (host->gpu_renderer->registerFont(id, ttf, ttf_len, token)) return 1;
    /* IDs 1 and 2 are the required bundled faces registered during host
     * initialization, before any surface exists. If either is rejected,
     * packet text cannot match engine layout; retire the whole renderer so
     * later presents and custom registrations negotiate pixel fallback. */
    if (id == 1 || id == 2) host->gpu_renderer.reset();
    return -1;
}

int native_sdk_windows_unregister_gpu_surface_font(Host *host, uint64_t id, uint64_t token) {
    if (!host) return -1;
    if (!host->gpu_renderer) return 0;
    return host->gpu_renderer->unregisterFont(id, token) ? 1 : -1;
}

int native_sdk_windows_present_gpu_surface_pixels(Host *host, uint64_t window_id, const char *label, size_t label_len, size_t width, size_t height, double scale, int has_dirty_rect, double dirty_x, double dirty_y, double dirty_width, double dirty_height, const uint8_t *rgba8, size_t rgba8_len) {
    if (!host || label_len == 0) return 0;
    auto found = host->native_views.find(nativeViewKey(window_id, slice(label, label_len)));
    if (found == host->native_views.end() || found->second.kind != kViewGpuSurface || !found->second.hwnd) return 0;
    if (!rgba8 || width == 0 || height == 0) return 0;
    if (width > INT_MAX || height > INT_MAX) return 0;
    if (rgba8_len != width * height * 4) return 0;
    NativeView &view = found->second;
    if (view.gpu_surface) view.gpu_surface->abandonContent();
    view.gpu_backend = 0;
    view.gpu_packet_decode_ns = 0;
    view.gpu_packet_draw_ns = 0;
    view.gpu_caption_sample_valid = false;
    auto owner = host->windows.find(view.window_id);
    const bool transparent_window = owner != host->windows.end() && owner->second.transparent;

    /* Straight RGBA8 -> top-down BGRA rows for a BI_RGB 32bpp DIB. The
     * surface is opaque (alpha_mode "opaque"), so no premultiply is
     * needed. The fourth byte is FORCED to 255, not copied: plain GDI
     * ignores it, but on hidden-titlebar windows the DWM frame extends
     * over the top band and composites its own caption material wherever
     * the redirection surface's alpha is 0 — the app's pixels must read
     * as opaque there or the whole header band would vanish under DWM
     * chrome (only the punched button hole yields on purpose). */
    const bool same_buffer = view.gpu_buf_width == (int)width && view.gpu_buf_height == (int)height &&
        view.gpu_bgra.size() == width * height * 4;
    const bool partial_update = has_dirty_rect != 0 && same_buffer && scale > 0 && std::isfinite(scale) &&
        std::isfinite(dirty_x) && std::isfinite(dirty_y) && std::isfinite(dirty_width) && std::isfinite(dirty_height);
    view.gpu_bgra.resize(width * height * 4);
    uint8_t *dst = view.gpu_bgra.data();
    size_t x0 = 0;
    size_t y0 = 0;
    size_t x1 = width;
    size_t y1 = height;
    RECT dirty_pixels = {};
    if (partial_update) {
        const double normalized_x0 = std::min(dirty_x, dirty_x + dirty_width);
        const double normalized_y0 = std::min(dirty_y, dirty_y + dirty_height);
        const double normalized_x1 = std::max(dirty_x, dirty_x + dirty_width);
        const double normalized_y1 = std::max(dirty_y, dirty_y + dirty_height);
        x0 = (size_t)std::max(0.0, std::min((double)width, std::floor(normalized_x0 * scale)));
        y0 = (size_t)std::max(0.0, std::min((double)height, std::floor(normalized_y0 * scale)));
        x1 = (size_t)std::max(0.0, std::min((double)width, std::ceil(normalized_x1 * scale)));
        y1 = (size_t)std::max(0.0, std::min((double)height, std::ceil(normalized_y1 * scale)));
        dirty_pixels = { (LONG)x0, (LONG)y0, (LONG)x1, (LONG)y1 };
    }
    /* Swizzle only the device-pixel rows touched by the retained CPU
     * raster. Unrepresentable commands still have an exact fallback,
     * but a 20x40 hover no longer converts a multi-megapixel surface. */
    for (size_t y_index = y0; y_index < y1; ++y_index) {
        for (size_t x_index = x0; x_index < x1; ++x_index) {
            const size_t index = y_index * width + x_index;
            const uint8_t *src = rgba8 + index * 4;
            const uint32_t alpha = transparent_window ? src[3] : 255;
            dst[index * 4 + 0] = transparent_window ? (uint8_t)((src[2] * alpha + 127) / 255) : src[2];
            dst[index * 4 + 1] = transparent_window ? (uint8_t)((src[1] * alpha + 127) / 255) : src[1];
            dst[index * 4 + 2] = transparent_window ? (uint8_t)((src[0] * alpha + 127) / 255) : src[0];
            dst[index * 4 + 3] = (uint8_t)alpha;
        }
    }
    view.gpu_buf_width = (int)width;
    view.gpu_buf_height = (int)height;

    /* Hidden-titlebar windows: keep the DWM caption material behind the
     * button cluster matched to the header the app just presented. */
    if (owner != host->windows.end()) syncHiddenCaptionColor(owner->second, view, rgba8, width, height);

    const size_t sample_index = ((height / 2) * width + width / 2) * 4;
    const uint8_t sr = rgba8[sample_index + 0];
    const uint8_t sg = rgba8[sample_index + 1];
    const uint8_t sb = rgba8[sample_index + 2];
    const uint8_t sa = rgba8[sample_index + 3];
    if (sr != 0 || sg != 0 || sb != 0) {
        view.gpu_nonblank = 1;
        view.gpu_sample_color = ((uint32_t)sa << 24) | ((uint32_t)sr << 16) | ((uint32_t)sg << 8) | (uint32_t)sb;
    }

    const bool layered_presented = owner != host->windows.end() && presentTransparentWindow(host, owner->second);
    if (!layered_presented) InvalidateRect(view.hwnd, partial_update ? &dirty_pixels : nullptr, FALSE);
    /* A present is the completion producer on the surface's single
     * frame-event scheduler: the completion event it arms is what
     * drives the runtime's frame loop (an armed animation presents,
     * this echo steps it again). The first present also retires the
     * placeholder pump — from here on frames exist only on demand. Its
     * emission carries the nonblank verdict and must not wait out the
     * minimized heartbeat (a window can launch minimized); steady-state
     * presents keep the heartbeat — they ARE the spin being throttled. */
    const bool first_present = !view.gpu_presented;
    view.gpu_presented = true;
    /* Transparent windows reveal only after the outer alpha bitmap was
     * accepted. A failed UpdateLayeredWindow can recover on a later
     * present; the deadline remains the final safety net. */
    if (owner != host->windows.end() && !owner->second.shown &&
        (!owner->second.transparent || layered_presented)) {
        showWindowImplicit(owner->second);
    }
    if (first_present) view.gpu_prompt_frame_pending = true;
    gpuSurfaceScheduleFrameEmission(host, view);
    return 1;
}

int native_sdk_windows_update_view(Host *host, uint64_t window_id, const char *label, size_t label_len, int has_frame, double x, double y, double width, double height, int has_layer, int layer, int has_visible, int visible, int has_enabled, int enabled, int has_role, const char *role, size_t role_len, int has_accessibility_label, const char *accessibility_label, size_t accessibility_label_len, int has_text, const char *text, size_t text_len, int has_command, const char *command, size_t command_len) {
    if (!host || label_len == 0) return 0;
    std::string label_string = slice(label, label_len);
    auto found = host->native_views.find(nativeViewKey(window_id, label_string));
    if (found == host->native_views.end() || !found->second.hwnd) return 0;
    NativeView &view = found->second;

    if (has_frame) {
        if (!validNativeViewFrame(x, y, width, height)) return 0;
        view.x = x;
        view.y = y;
        view.width = width;
        view.height = height;
        applyNativeViewFrame(host, view);
        applyNativeChildFrames(host, window_id, view.label);
    }
    if (has_layer) view.layer = layer;
    if (has_visible) view.visible = visible != 0;
    if (has_enabled) view.enabled = enabled != 0;
    if (has_role) view.role = slice(role, role_len);
    if (has_accessibility_label) view.accessibility_label = slice(accessibility_label, accessibility_label_len);
    if (has_text) {
        view.text = slice(text, text_len);
        view.explicit_text = text_len > 0;
    }
    if (has_command) view.command = slice(command, command_len);

    bool update_text = has_text || (has_role && !view.explicit_text);
    std::string display_text = has_text ? view.text : nativeViewDisplayText(view);
    if (has_visible || has_enabled || has_role || has_accessibility_label || update_text) applyNativeViewState(view, update_text, display_text);
    if (has_layer) reorderWindowChildren(host, window_id);
    if (view.kind == kViewGpuSurface && (has_frame || has_layer || has_visible)) {
        auto window = host->windows.find(window_id);
        if (window != host->windows.end() && window->second.transparent) {
            (void)presentTransparentWindow(host, window->second);
        }
    }
    return 1;
}

int native_sdk_windows_set_view_frame(Host *host, uint64_t window_id, const char *label, size_t label_len, double x, double y, double width, double height) {
    return native_sdk_windows_update_view(host, window_id, label, label_len, 1, x, y, width, height, 0, 0, 0, 1, 0, 1, 0, "", 0, 0, "", 0, 0, "", 0, 0, "", 0);
}

int native_sdk_windows_set_view_visible(Host *host, uint64_t window_id, const char *label, size_t label_len, int visible) {
    if (!host || !label_len) return 0;
    const auto name = slice(label, label_len);
    if (name == "main") return 0;
    auto found = host->webviews.find(webViewKey(window_id, name));
    if (found != host->webviews.end()) {
        auto &view = found->second;
        HWND focus = GetFocus();
        bool focused = focus == view.hwnd || IsChild(view.hwnd, focus);
#if NATIVE_SDK_HAS_WEBVIEW2
        if (view.controller && FAILED(view.controller->put_IsVisible(visible ? TRUE : FALSE))) return 0;
#endif
        view.visible = visible != 0;
        ShowWindow(view.hwnd, view.visible ? SW_SHOWNA : SW_HIDE);
        syncTopResizeStrip(host, window_id);
        if (!visible && focused) {
            auto main = host->webviews.find(webViewKey(window_id, "main"));
            if (main != host->webviews.end()) {
                SetFocus(main->second.hwnd);
#if NATIVE_SDK_HAS_WEBVIEW2
                if (main->second.controller) main->second.controller->MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
#endif
            }
        }
        return 1;
    }
    return native_sdk_windows_update_view(host, window_id, label, label_len, 0, 0, 0, 0, 0, 0, 0, 1, visible, 0, 1, 0, "", 0, 0, "", 0, 0, "", 0, 0, "", 0);
}

int native_sdk_windows_focus_view(Host *host, uint64_t window_id, const char *label, size_t label_len) {
    if (!host || label_len == 0) return 0;
    std::string label_string = slice(label, label_len);
    if (label_string == "main") {
        auto window = host->windows.find(window_id);
        if (window == host->windows.end() || !window->second.hwnd) return 0;
        SetFocus(window->second.hwnd);
        return GetFocus() == window->second.hwnd ? 1 : 0;
    }
    auto webview = host->webviews.find(webViewKey(window_id, label_string));
    if (webview != host->webviews.end() && webview->second.hwnd) {
        SetFocus(webview->second.hwnd);
        return GetFocus() == webview->second.hwnd ? 1 : 0;
    }
    auto found = host->native_views.find(nativeViewKey(window_id, label_string));
    if (found == host->native_views.end() || !found->second.hwnd || !found->second.visible || !found->second.enabled) return 0;
    SetFocus(found->second.hwnd);
    return GetFocus() == found->second.hwnd ? 1 : 0;
}

int native_sdk_windows_close_view(Host *host, uint64_t window_id, const char *label, size_t label_len) {
    if (!host || label_len == 0) return 0;
    std::string label_string = slice(label, label_len);
    std::string key = nativeViewKey(window_id, label_string);
    if (host->native_views.find(key) == host->native_views.end()) return 0;
    destroyNativeViewAndChildren(host, key);
    reorderWindowChildren(host, window_id);
    auto window = host->windows.find(window_id);
    if (window != host->windows.end() && window->second.transparent) {
        (void)presentTransparentWindow(host, window->second);
    }
    return 1;
}

WindowsOpenDialogResult native_sdk_windows_show_open_dialog(Host *host, const WindowsOpenDialogOpts *opts, char *buffer, size_t buffer_len) {
    WindowsOpenDialogResult result = {};
    /* A session end is unwinding the app's dispatch (endSession): a new
     * dialog would hold it again, so it answers as cancelled. */
    if (!host || !opts || !buffer || buffer_len == 0 || host->session_ending) return result;
    bool uninitialize = false;
    if (!initializeCom(&uninitialize)) return result;

    std::vector<std::wstring> paths;
    if (SUCCEEDED(showOpenDialogOn(parentWindow(host), openDialogSpec(opts), &paths))) {
        size_t offset = 0;
        size_t written_count = 0;
        for (const std::wstring &path : paths) {
            if (!appendPathToBuffer(buffer, buffer_len, &offset, &written_count, path)) break;
        }
        result.count = written_count;
        result.bytes_written = offset;
    }

    finishCom(uninitialize);
    return result;
}

size_t native_sdk_windows_show_save_dialog(Host *host, const WindowsSaveDialogOpts *opts, char *buffer, size_t buffer_len) {
    /* Cancelled during a session end, like the open dialog. */
    if (!host || !opts || !buffer || buffer_len == 0 || host->session_ending) return 0;
    bool uninitialize = false;
    if (!initializeCom(&uninitialize)) return 0;

    size_t written = 0;
    std::wstring path;
    if (SUCCEEDED(showSaveDialogOn(parentWindow(host), saveDialogSpec(opts), &path)) && !path.empty()) {
        std::string utf8_path = narrow(path);
        if (utf8_path.size() > buffer_len) {
            written = overflowSize(buffer_len);
        } else {
            written = utf8_path.size();
            if (written > 0) memcpy(buffer, utf8_path.data(), written);
        }
    }

    finishCom(uninitialize);
    return written;
}

/* Returns the pressed button (0 primary, 1 secondary, 2 tertiary), or -1
 * when a session end left the dialog unanswered: it was cancelled to let
 * the app's dispatch unwind (endSession), or never shown because one is
 * unwinding. */
int native_sdk_windows_show_message_dialog(Host *host, const WindowsMessageDialogOpts *opts) {
    if (!host || !opts) return 0;
    if (host->session_ending) return -1;
    const DialogRequest spec = messageDialogSpec(opts);
    if (TaskDialogIndirectFn task_dialog = taskDialogIndirect()) {
        int pressed = 100;
        HRESULT hr = runTaskDialog(task_dialog, parentWindow(host), spec, &pressed);
        if (host->session_ending) return -1;
        if (FAILED(hr)) return 0;
        return taskDialogButton(spec, pressed, true);
    }
    const int result = runMessageBox(parentWindow(host), spec);
    if (host->session_ending) return -1;
    return messageBoxButton(spec, result);
}

/* Show a dialog without blocking: it runs on a thread of its own and
 * reports through native_sdk_windows_poll_dialog_result after a wake.
 * The owner is the request's window unless something else already
 * disabled it (another modal on it), as Electron does: this dialog would
 * otherwise re-enable a window still held by that one when it closes.
 * Returns 0 when nothing was started. */
int native_sdk_windows_request_dialog(Host *host, const WindowsDialogRequest *request) {
    if (!host || !request || request->id == 0 || host->session_ending || host->shutdown_delivered) return 0;
    if (host->dialogs.count(request->id) != 0) return 0;
    auto dialog = std::make_shared<DialogRequest>();
    switch (request->kind) {
        case kDialogOpen:
            if (!request->open_opts) return 0;
            *dialog = openDialogSpec(request->open_opts);
            break;
        case kDialogSave:
            if (!request->save_opts) return 0;
            *dialog = saveDialogSpec(request->save_opts);
            break;
        case kDialogMessage:
            if (!request->message_opts) return 0;
            *dialog = messageDialogSpec(request->message_opts);
            break;
        default:
            return 0;
    }
    dialog->id = request->id;
    auto window = host->windows.find(request->parent_window_id);
    if (request->parent_window_id != 0 && window != host->windows.end() && window->second.hwnd && IsWindowEnabled(window->second.hwnd)) {
        dialog->owner = window->second.hwnd;
        dialog->parent_window_id = request->parent_window_id;
    }
    try {
        std::thread(runDialogThread, host->dialog_queue, dialog).detach();
    } catch (...) {
        return 0;
    }
    host->dialogs[dialog->id] = dialog;
    return 1;
}

void native_sdk_windows_cancel_dialog(Host *host, uint64_t id) {
    if (!host) return;
    auto found = host->dialogs.find(id);
    if (found != host->dialogs.end()) cancelDialog(host, *found->second);
}

/* Hand back the oldest finished dialog. Returns 0 when none is waiting. */
int native_sdk_windows_poll_dialog_result(Host *host, char *buffer, size_t buffer_len, WindowsDialogResult *result) {
    if (!host || !result) return 0;
    std::shared_ptr<DialogRequest> dialog;
    {
        std::lock_guard<std::mutex> lock(host->dialog_queue->mutex);
        if (host->dialog_queue->finished.empty()) return 0;
        dialog = host->dialog_queue->finished.front();
        host->dialog_queue->finished.pop_front();
    }
    host->dialogs.erase(dialog->id);
    *result = {};
    result->id = dialog->id;
    result->outcome = dialog->outcome;
    result->button = dialog->button;
    size_t offset = 0;
    size_t count = 0;
    for (const std::string &path : dialog->paths) {
        const size_t needed = path.size() + (count > 0 ? 1 : 0);
        if (!buffer || needed > buffer_len - offset) {
            /* More paths than the runtime holds: a failure, not a
             * silently shortened selection. */
            result->outcome = kDialogFailed;
            offset = 0;
            count = 0;
            break;
        }
        if (count > 0) buffer[offset++] = '\n';
        memcpy(buffer + offset, path.data(), path.size());
        offset += path.size();
        count += 1;
    }
    result->count = count;
    result->bytes_written = offset;
    return 1;
}

/* token: the opaque binding the platform layer created for this
 * notification's commands; empty when it carries none. */
int native_sdk_windows_show_notification(Host *host, const char *title, size_t title_len, const char *subtitle, size_t subtitle_len, const char *body, size_t body_len, const char *notification_id, size_t notification_id_len, const char *action_label, size_t action_label_len, const char *token, size_t token_len) {
    if (!host || !title || title_len == 0) return 0;
    if ((subtitle_len > 0 && !subtitle) || (body_len > 0 && !body) ||
        (notification_id_len > 0 && !notification_id) ||
        (action_label_len > 0 && !action_label) ||
        (token_len > 0 && !token)) return 0;
    /* Toasts are attributed to the process's AppUserModelID, which the
     * host derives from the bundle id; without one there is no identity
     * to show them under. */
    if (host->bundle_id.empty()) return 0;
    return native_sdk_toast::show(host->toasts, loopWindow(host), kToastActivationMessage,
        widen(host->bundle_id), host->bundle_id, widen(host->app_name), widen(host->icon_path),
        widen(slice(title, title_len)), widen(slice(subtitle, subtitle_len)), widen(slice(body, body_len)),
        slice(notification_id, notification_id_len), widen(slice(action_label, action_label_len)),
        slice(token, token_len)) ? 1 : 0;
}

/* Take the shell fields the app gives at creation or in a live update,
 * then add or update the icon from them. When the shell refuses a live
 * update (Explorer is restarting), the cache keeps the app's latest state
 * and Explorer's TaskbarCreated adds the icon from it. A refused create
 * leaves no tray: the app is told it failed. */
static bool applyTrayShell(Host *host, const char *icon_path, size_t icon_path_len, const char *tooltip, size_t tooltip_len, int visible, const char *activation_command, size_t activation_command_len, const char *alternate_activation_command, size_t alternate_activation_command_len, const char *open_command, size_t open_command_len) {
    if (!ensureTrayWindow(host)) return false;
    host->tray_icon_path = slice(icon_path, icon_path_len);
    host->tray_tooltip = slice(tooltip, tooltip_len);
    host->tray_visible = visible != 0;
    host->tray_activation_command = slice(activation_command, activation_command_len);
    host->tray_alternate_activation_command = slice(alternate_activation_command, alternate_activation_command_len);
    host->tray_open_command = slice(open_command, open_command_len);
    return showNotificationIcon(host);
}

int native_sdk_windows_create_tray(Host *host, const char *icon_path, size_t icon_path_len, const char *tooltip, size_t tooltip_len, int visible, const char *activation_command, size_t activation_command_len, const char *alternate_activation_command, size_t alternate_activation_command_len, const char *open_command, size_t open_command_len) {
    if (!host) return 0;
    if (!applyTrayShell(host, icon_path, icon_path_len, tooltip, tooltip_len, visible, activation_command, activation_command_len, alternate_activation_command, alternate_activation_command_len, open_command, open_command_len)) return 0;
    host->tray_active = true;
    return 1;
}

/* A live shell update: icon, tooltip, visibility and the click commands,
 * without recreating the icon, so it keeps its place in the notification
 * area. */
int native_sdk_windows_update_tray_shell(Host *host, const char *icon_path, size_t icon_path_len, const char *tooltip, size_t tooltip_len, int visible, const char *activation_command, size_t activation_command_len, const char *alternate_activation_command, size_t alternate_activation_command_len, const char *open_command, size_t open_command_len) {
    if (!host || !host->tray_active) return 0;
    return applyTrayShell(host, icon_path, icon_path_len, tooltip, tooltip_len, visible, activation_command, activation_command_len, alternate_activation_command, alternate_activation_command_len, open_command, open_command_len) ? 1 : 0;
}

int native_sdk_windows_update_tray_menu(Host *host, const uint32_t *item_ids, const char *const *labels, const size_t *label_lens, const int *separators, const int *enabled_flags, const char *const *details, const size_t *detail_lens, const int *roles, const char *const *keys, const size_t *key_lens, const uint32_t *modifiers, size_t count) {
    if (!host || !host->tray_active) return 0;
    host->tray_items.clear();
    if (count > 0 && (!item_ids || !labels || !label_lens || !separators || !enabled_flags || !details || !detail_lens || !roles || !keys || !key_lens || !modifiers)) return 0;
    host->tray_items.reserve(count);
    for (size_t index = 0; index < count; ++index) {
        TrayItem item;
        item.id = item_ids[index];
        item.label = slice(labels[index], label_lens[index]);
        item.detail = slice(details[index], detail_lens[index]);
        item.role = roles[index];
        // Shortcut validation accepts ASCII uppercase keys, while Windows key
        // events are normalized to lowercase before matching.
        item.key = lowerAscii(slice(keys[index], key_lens[index]));
        item.modifiers = modifiers[index];
        item.separator = separators[index] != 0;
        item.enabled = enabled_flags[index] != 0;
        if (!item.separator) item.command_id = kTrayCommandBase + static_cast<uint32_t>(index);
        host->tray_items.push_back(item);
    }
    return 1;
}

void native_sdk_windows_remove_tray(Host *host) {
    if (!host) return;
    host->tray_active = false;
    host->tray_items.clear();
    host->tray_activation_command.clear();
    host->tray_alternate_activation_command.clear();
    host->tray_open_command.clear();
    removeNotificationIcon(host);
    destroyNotificationIcon(host);
}

int native_sdk_windows_open_external_url(Host *host, const char *url, size_t url_len) {
    (void)host;
    if (!url || url_len == 0) return 0;
    std::wstring target = widen(slice(url, url_len));
    HINSTANCE result = ShellExecuteW(nullptr, L"open", target.c_str(), nullptr, nullptr, SW_SHOWNORMAL);
    return reinterpret_cast<intptr_t>(result) > 32 ? 1 : 0;
}

int native_sdk_windows_reveal_path(Host *host, const char *path, size_t path_len) {
    (void)host;
    if (!path || path_len == 0) return 0;
    std::wstring target = widen(slice(path, path_len));
    std::wstring args = L"/select,\"" + target + L"\"";
    HINSTANCE result = ShellExecuteW(nullptr, L"open", L"explorer.exe", args.c_str(), nullptr, SW_SHOWNORMAL);
    return reinterpret_cast<intptr_t>(result) > 32 ? 1 : 0;
}

// AssocQueryStringW from shlwapi, loaded on demand as advapi32 is for
// credentials, so the host links nothing new. Writes the answer to `out`.
static HRESULT assocQueryString(DWORD flags, int what, const wchar_t *assoc, std::wstring &out) {
    out.clear();
    HMODULE shlwapi = LoadLibraryW(L"shlwapi.dll");
    if (!shlwapi) return HRESULT_FROM_WIN32(GetLastError());
    using AssocQueryStringFn = HRESULT(WINAPI *)(DWORD, int, LPCWSTR, LPCWSTR, LPWSTR, DWORD *);
    auto query = reinterpret_cast<AssocQueryStringFn>(GetProcAddress(shlwapi, "AssocQueryStringW"));
    if (!query) {
        FreeLibrary(shlwapi);
        return HRESULT_FROM_WIN32(ERROR_PROC_NOT_FOUND);
    }
    constexpr DWORD assocf_notruncate = 0x00000020;
    wchar_t value[512];
    DWORD count = 512;
    HRESULT hr = query(flags | assocf_notruncate, what, assoc, nullptr, value, &count);
    FreeLibrary(shlwapi);
    if (hr == S_OK) out.assign(value);
    return hr;
}

// The extension of the last path component, with its dot; empty when the
// file name has none.
static std::wstring fileExtension(const std::wstring &path) {
    const size_t name = path.find_last_of(L"\\/");
    const size_t dot = path.find_last_of(L'.');
    if (dot == std::wstring::npos || (name != std::wstring::npos && dot < name)) return std::wstring();
    return path.substr(dot);
}

// Whether the shell has an application for `key`, a file extension or a
// class. The "Unknown" class does not count: through it ShellExecuteEx
// shows the "How do you want to open this?" picker even with
// SEE_MASK_FLAG_NO_UI. The ProgId resolves for every handler a
// double-click uses (classic and packaged apps, executables, shortcuts,
// scripts) and fails only where the shell would fall back to Unknown; a
// friendly app name or a command line does not exist for all of them.
static bool shellHasApplication(const std::wstring &key) {
    if (key.empty()) return false;
    constexpr DWORD assocf_init_ignoreunknown = 0x00000400;
    constexpr int assocstr_progid = 20;
    std::wstring progid;
    return assocQueryString(assocf_init_ignoreunknown, assocstr_progid, key.c_str(), progid) == S_OK && !progid.empty();
}

// Open a file or folder by its association, or with the class `app` names
// (a ProgId, as native_sdk_windows_default_app returns it). An explicit
// class overrides the file's own association, which stays untouched; the
// shell expands that class's command line, so nothing is parsed here.
// Returns 1 when the shell accepted the request, -1 when the path does not
// exist, -2 when no handler applies (no association, or a class without a
// usable command), -3 when access is denied, -4 for other failures, and 0
// for an invalid call.
int native_sdk_windows_open_path(Host *host, const char *path, size_t path_len, const char *app, size_t app_len) {
    (void)host;
    if (!path || path_len == 0 || (!app && app_len > 0)) return 0;
    std::wstring target = widen(slice(path, path_len));
    // An explicit class hands the path to that application without the
    // shell looking at the file, so check that it exists first.
    const DWORD attributes = GetFileAttributesW(target.c_str());
    if (attributes == INVALID_FILE_ATTRIBUTES) {
        return GetLastError() == ERROR_ACCESS_DENIED ? -3 : -1;
    }
    std::wstring app_class = app_len > 0 ? widen(slice(app, app_len)) : std::wstring();
    // A folder always opens in Explorer; a file needs a real handler for
    // its extension, or the class must name one.
    if (app_len > 0) {
        if (!shellHasApplication(app_class)) return -2;
    } else if ((attributes & FILE_ATTRIBUTE_DIRECTORY) == 0) {
        if (!shellHasApplication(fileExtension(target))) return -2;
    }
    SHELLEXECUTEINFOW info{};
    info.cbSize = sizeof(info);
    // No UI: a missing handler comes back as an error for the app to
    // report, not as the shell's "How do you want to open this?" prompt.
    info.fMask = SEE_MASK_FLAG_NO_UI | (app_len > 0 ? SEE_MASK_CLASSNAME : 0);
    // The class's default verb, as a double-click in Explorer uses.
    info.lpVerb = nullptr;
    info.lpFile = target.c_str();
    info.lpClass = app_len > 0 ? app_class.c_str() : nullptr;
    info.nShow = SW_SHOWNORMAL;
    if (ShellExecuteExW(&info)) return 1;
    switch (GetLastError()) {
    case ERROR_NO_ASSOCIATION:
    // The path exists, so a missing file here is the handler's program.
    case ERROR_FILE_NOT_FOUND:
    case ERROR_PATH_NOT_FOUND:
        return -2;
    case ERROR_ACCESS_DENIED:
        return -3;
    default:
        return -4;
    }
}

// The ProgId the shell uses for URLs with `scheme` (for https, the default
// browser). AssocQueryString reads the current user's choice from Default
// apps, which HKCR alone does not reflect. Returns 1 with the UTF-8 id in
// `buffer`, -1 when no handler is registered, -2 for other failures, and 0
// for an invalid call.
int native_sdk_windows_default_app(Host *host, const char *scheme, size_t scheme_len, char *buffer, size_t buffer_len, size_t *out_len) {
    (void)host;
    if (!scheme || scheme_len == 0 || !buffer || !out_len) return 0;
    *out_len = 0;
    constexpr DWORD assocf_is_protocol = 0x00001000;
    constexpr int assocstr_progid = 20;
    std::wstring progid;
    HRESULT hr = assocQueryString(assocf_is_protocol, assocstr_progid, widen(slice(scheme, scheme_len)).c_str(), progid);
    if (hr == HRESULT_FROM_WIN32(ERROR_NO_ASSOCIATION)) return -1;
    if (hr != S_OK) return -2;
    std::string id = narrow(progid);
    if (id.empty()) return -1;
    if (id.size() > buffer_len) return -2;
    memcpy(buffer, id.data(), id.size());
    *out_len = id.size();
    return 1;
}

// The WebView2 runtime version the app's WebViews run: the newest
// environment's BrowserVersionString once a WebView has created one, else
// the version the loader picks for a new environment. Neither starts the
// engine. Returns 1 with the UTF-8 version in `buffer` (empty when no
// runtime is found, and always in a build without the web layer) and 0
// for an invalid call.
int native_sdk_windows_web_engine_version(Host *host, char *buffer, size_t buffer_len, size_t *out_len) {
    if (!host || !buffer || !out_len) return 0;
    *out_len = 0;
#if NATIVE_SDK_HAS_WEBVIEW2
    std::string version;
    {
        std::lock_guard<std::mutex> lock(host->engine_version_mutex);
        version = host->engine_version;
    }
    if (version.empty()) version = availableEngineVersion();
    if (version.size() > buffer_len) return 0;
    memcpy(buffer, version.data(), version.size());
    *out_len = version.size();
#endif
    return 1;
}

int native_sdk_windows_add_recent_document(Host *host, const char *path, size_t path_len) {
    (void)host;
    if (!path || path_len == 0) return 0;
    std::wstring target = widen(slice(path, path_len));
    SHAddToRecentDocs(SHARD_PATHW, target.c_str());
    return 1;
}

int native_sdk_windows_clear_recent_documents(Host *host) {
    (void)host;
    SHAddToRecentDocs(SHARD_PIDL, nullptr);
    return 1;
}

#ifdef NATIVE_SDK_CREDENTIAL_TEST
static BOOL WINAPI testCredentialWrite(PCREDENTIALW, DWORD) {
    SetLastError(0x80000001u); // Exercise unsigned DWORD widening.
    return FALSE;
}
#endif

int native_sdk_windows_set_credential(Host *host, const char *service, size_t service_len, const char *account, size_t account_len, const char *secret, size_t secret_len, native_sdk_credential_status_t *out_status) {
    (void)host;
    if (!service || service_len == 0 || !account || account_len == 0 || (!secret && secret_len > 0) || secret_len > UINT32_MAX) return 0;
    if (secret_len > CRED_MAX_CREDENTIAL_BLOB_SIZE) return -4;
    HMODULE advapi = LoadLibraryW(L"advapi32.dll");
    if (!advapi) return 0;
    auto cred_write = reinterpret_cast<BOOL (WINAPI *)(PCREDENTIALW, DWORD)>(GetProcAddress(advapi, "CredWriteW"));
    if (!cred_write) {
        FreeLibrary(advapi);
        return 0;
    }

    std::string service_string = slice(service, service_len);
    std::string account_string = slice(account, account_len);
    std::wstring target = credentialTarget(service_string, account_string);
    std::wstring user_name = widen(account_string);
    CREDENTIALW credential = {};
    credential.Type = CRED_TYPE_GENERIC;
    credential.TargetName = const_cast<LPWSTR>(target.c_str());
    credential.CredentialBlobSize = static_cast<DWORD>(secret_len);
    credential.CredentialBlob = reinterpret_cast<LPBYTE>(const_cast<char *>(secret));
    credential.Persist = CRED_PERSIST_LOCAL_MACHINE;
    credential.UserName = const_cast<LPWSTR>(user_name.c_str());

#ifdef NATIVE_SDK_CREDENTIAL_TEST
    cred_write = testCredentialWrite;
#endif
    BOOL ok = cred_write(&credential, 0);
    DWORD error = ok ? ERROR_SUCCESS : GetLastError();
    out_status->code = error;
    FreeLibrary(advapi);
    if (ok) return 1;
    return error == ERROR_ACCESS_DENIED ? -3 : -1;
}

size_t native_sdk_windows_get_credential(Host *host, const char *service, size_t service_len, const char *account, size_t account_len, char *buffer, size_t buffer_len, native_sdk_credential_status_t *out_status) {
    (void)host;
    if (!service || service_len == 0 || !account || account_len == 0 || (!buffer && buffer_len > 0)) return SIZE_MAX - 1;
    HMODULE advapi = LoadLibraryW(L"advapi32.dll");
    if (!advapi) return SIZE_MAX - 1;
    auto cred_read = reinterpret_cast<BOOL (WINAPI *)(LPCWSTR, DWORD, DWORD, PCREDENTIALW *)>(GetProcAddress(advapi, "CredReadW"));
    auto cred_free = reinterpret_cast<void (WINAPI *)(PVOID)>(GetProcAddress(advapi, "CredFree"));
    if (!cred_read || !cred_free) {
        FreeLibrary(advapi);
        return SIZE_MAX - 1;
    }

    std::wstring target = credentialTarget(slice(service, service_len), slice(account, account_len));
    PCREDENTIALW credential = nullptr;
    BOOL ok = cred_read(target.c_str(), CRED_TYPE_GENERIC, 0, &credential);
    if (!ok || !credential) {
        DWORD error = GetLastError();
        if (!ok) out_status->code = error;
        FreeLibrary(advapi);
        if (error == ERROR_NOT_FOUND) return SIZE_MAX;
        return error == ERROR_ACCESS_DENIED ? SIZE_MAX - 3 : SIZE_MAX - 1;
    }

    size_t secret_len = credential->CredentialBlobSize;
    if (secret_len > buffer_len) {
        cred_free(credential);
        FreeLibrary(advapi);
        return secret_len;
    }
    if (secret_len > 0) memcpy(buffer, credential->CredentialBlob, secret_len);
    cred_free(credential);
    FreeLibrary(advapi);
    return secret_len;
}

int native_sdk_windows_delete_credential(Host *host, const char *service, size_t service_len, const char *account, size_t account_len, native_sdk_credential_status_t *out_status) {
    (void)host;
    if (!service || service_len == 0 || !account || account_len == 0) return 0;
    HMODULE advapi = LoadLibraryW(L"advapi32.dll");
    if (!advapi) return -1;
    auto cred_delete = reinterpret_cast<BOOL (WINAPI *)(LPCWSTR, DWORD, DWORD)>(GetProcAddress(advapi, "CredDeleteW"));
    if (!cred_delete) {
        FreeLibrary(advapi);
        return -1;
    }

    std::wstring target = credentialTarget(slice(service, service_len), slice(account, account_len));
    BOOL ok = cred_delete(target.c_str(), CRED_TYPE_GENERIC, 0);
    DWORD error = ok ? ERROR_SUCCESS : GetLastError();
    out_status->code = error;
    FreeLibrary(advapi);
    if (ok) return 1;
    if (error == ERROR_NOT_FOUND) return 0;
    return error == ERROR_ACCESS_DENIED ? -3 : -1;
}

size_t native_sdk_windows_format_local_time(Host *host, int64_t timestamp_ms, int style, char *buffer, size_t buffer_len) {
    (void)host;
    if (!buffer || buffer_len == 0 || style < 0 || style > 2) return 0;

    const long double ticks_value = static_cast<long double>(timestamp_ms) * 10000.0L + 116444736000000000.0L;
    if (ticks_value < 0.0L || ticks_value > static_cast<long double>(UINT64_MAX)) return 0;
    ULARGE_INTEGER ticks = {};
    ticks.QuadPart = static_cast<uint64_t>(ticks_value);
    FILETIME utc = { ticks.LowPart, ticks.HighPart };
    SYSTEMTIME utc_system_time = {};
    SYSTEMTIME system_time = {};
    if (!FileTimeToSystemTime(&utc, &utc_system_time) ||
        !SystemTimeToTzSpecificLocalTimeEx(nullptr, &utc_system_time, &system_time)) return 0;

    wchar_t date_text[128] = {};
    wchar_t time_text[128] = {};
    if ((style == 0 || style == 2) && GetDateFormatEx(LOCALE_NAME_USER_DEFAULT, DATE_SHORTDATE, &system_time, nullptr, date_text, ARRAYSIZE(date_text), nullptr) == 0) return 0;
    if ((style == 1 || style == 2) && GetTimeFormatEx(LOCALE_NAME_USER_DEFAULT, 0, &system_time, nullptr, time_text, ARRAYSIZE(time_text)) == 0) return 0;

    std::wstring text;
    if (style == 0) text = date_text;
    else if (style == 1) text = time_text;
    else text = std::wstring(date_text) + L" " + time_text;
    if (text.empty()) return 0;
    const int needed = WideCharToMultiByte(CP_UTF8, 0, text.data(), static_cast<int>(text.size()), nullptr, 0, nullptr, nullptr);
    if (needed <= 0 || static_cast<size_t>(needed) > buffer_len) return 0;
    if (WideCharToMultiByte(CP_UTF8, 0, text.data(), static_cast<int>(text.size()), buffer, needed, nullptr, nullptr) != needed) return 0;
    return static_cast<size_t>(needed);
}

int native_sdk_windows_create_webview(Host *host, uint64_t window_id, const char *label, size_t label_len, const char *url, size_t url_len, double x, double y, double width, double height, int layer, int transparent, int bridge_enabled) {
#if !NATIVE_SDK_HAS_WEBVIEW2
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
    if (!host || label_len == 0 || url_len == 0 || !validChildWebViewFrame(x, y, width, height)) return 0;
    auto window = host->windows.find(window_id);
    if (window == host->windows.end() || !window->second.hwnd) return 0;
    if (window->second.transparent) return 0;
    std::string label_string = slice(label, label_len);
    std::string key = webViewKey(window_id, label_string);
    if (host->webviews.find(key) != host->webviews.end()) return 0;

    std::string url_string = slice(url, url_len);
    const auto *policy = webViewPolicy(host, label_string);
    if (policy && !childAllowsUrl(policy, url_string)) return 0;
    /* The requested frame is in logical points (frame_explicit child
     * webviews scale like native view frames); physical placement at
     * the owning window's DPI. */
    const double frame_scale = (double)dpiForWindow(window->second.hwnd) / 96.0;
    HWND hwnd = CreateWindowExW(
        0,
        L"STATIC",
        L"",
        WS_CHILD | WS_VISIBLE | WS_CLIPSIBLINGS | WS_CLIPCHILDREN,
        webViewCoord(x * frame_scale),
        webViewCoord(y * frame_scale),
        webViewExtent(width * frame_scale),
        webViewExtent(height * frame_scale),
        window->second.hwnd,
        nullptr,
        host->instance,
        nullptr);
    if (!hwnd) return 0;

    ChildWebView webview;
    webview.window_id = window_id;
    webview.engine_generation = host->next_engine_generation++;
    webview.hwnd = hwnd;
    webview.label = label_string;
    webview.url = url_string;
    webview.x = x;
    webview.y = y;
    webview.width = width;
    webview.height = height;
    webview.layer = layer;
    webview.creation_order = host->next_child_order++;
    webview.transparent = transparent != 0;
    webview.bridge_enabled = (bridge_enabled & 1) != 0;
    webview.window_drag_regions = (bridge_enabled & 2) != 0;
    inheritAssetSourceForUrl(host, window_id, webview, url_string);
    host->webviews[key] = webview;
    applyChildWebViewLayer(host, window_id, label_string);
    if (FAILED(createChildWebView(host, key))) {
        DestroyWindow(hwnd);
        host->webviews.erase(key);
        syncTopResizeStrip(host, window_id);
        return 0;
    }
    return 1;
#endif
}

int native_sdk_windows_set_webview_frame(Host *host, uint64_t window_id, const char *label, size_t label_len, double x, double y, double width, double height) {
    if (!host || label_len == 0 || !validChildWebViewFrame(x, y, width, height)) return 0;
    std::string label_string = slice(label, label_len);
    auto found = host->webviews.find(webViewKey(window_id, label_string));
    if (found == host->webviews.end() || !found->second.hwnd) return 0;
    found->second.x = x;
    found->second.y = y;
    found->second.width = width;
    found->second.height = height;
    found->second.frame_explicit = true;
    const double frame_scale = webViewFrameScale(found->second);
    MoveWindow(found->second.hwnd, webViewCoord(x * frame_scale), webViewCoord(y * frame_scale), webViewExtent(width * frame_scale), webViewExtent(height * frame_scale), TRUE);
#if NATIVE_SDK_HAS_WEBVIEW2
    if (found->second.controller) {
        RECT bounds = webViewRect(found->second);
        found->second.controller->put_Bounds(bounds);
    }
#endif
    syncTopResizeStrip(host, window_id);
    return 1;
}

int native_sdk_windows_webview_action(Host *host, uint64_t window_id, const char *label, size_t label_len, int action) {
#if !NATIVE_SDK_HAS_WEBVIEW2
    (void)host; (void)window_id; (void)label; (void)label_len; (void)action;
    return 0;
#else
    if (!host || !label_len) return 0;
    auto found = host->webviews.find(webViewKey(window_id, slice(label, label_len)));
    if (found == host->webviews.end() || found->second.label == "main") return 0;
    auto &view = found->second;
    if (action == NATIVE_SDK_STOP) {
        if (!view.webview || !view.loading_navigation) return 1;
        view.interrupted = true;
        if (FAILED(view.webview->Stop())) {
            view.interrupted = false;
            return 0;
        }
        return 1;
    }
    if (action == NATIVE_SDK_RELOAD) {
        if (view.committed && view.webview) return SUCCEEDED(view.webview->Reload());
        loadOrRelaunchChildWebView(host, found->first);
        return 1;
    }
    if (!view.webview) return 1;
    BOOL available = FALSE;
    if (action == NATIVE_SDK_GO_BACK) {
        if (FAILED(view.webview->get_CanGoBack(&available))) return 0;
        if (!available) return 1;
        // Chromium's browser-level GoBack can skip a pushState entry
        // created without user activation. Step by one in page history.
        if (view.same_document) return SUCCEEDED(view.webview->ExecuteScript(L"history.back()", nullptr));
        return SUCCEEDED(view.webview->GoBack());
    }
    if (action == NATIVE_SDK_GO_FORWARD)
        return SUCCEEDED(view.webview->get_CanGoForward(&available)) && (!available || SUCCEEDED(view.webview->GoForward()));
    return 0;
#endif
}

int native_sdk_windows_navigate_webview(Host *host, uint64_t window_id, const char *label, size_t label_len, const char *url, size_t url_len) {
#if !NATIVE_SDK_HAS_WEBVIEW2
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    (void)url;
    (void)url_len;
    return 0;
#else
    if (!host || label_len == 0 || url_len == 0) return 0;
    auto found = host->webviews.find(webViewKey(window_id, slice(label, label_len)));
    if (found == host->webviews.end() || !found->second.hwnd) return 0;
    const std::string target = slice(url, url_len);
    const auto *policy = webViewPolicy(host, found->second.label);
    if (policy && !childAllowsUrl(policy, target, &found->second)) return 0;
    found->second.url = target;
    if (!inheritAssetSourceForUrl(host, window_id, found->second, found->second.url)) {
        found->second.source_kind = 1;
    }
    // WebView2 initializes asynchronously; a view whose engine is starting
    // loads the newest URL in the creation callback, and one whose engine is
    // gone starts a replacement that loads it.
    loadOrRelaunchChildWebView(host, found->first);
    return 1;
#endif
}

int native_sdk_windows_reload_webview(Host *host, uint64_t window_id, const char *label, size_t label_len) {
#if !NATIVE_SDK_HAS_WEBVIEW2
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    return 0;
#else
    if (!host || label_len == 0) return 0;
    auto found = host->webviews.find(webViewKey(window_id, slice(label, label_len)));
    if (found == host->webviews.end() || !found->second.hwnd) return 0;
    loadOrRelaunchChildWebView(host, found->first);
    return 1;
#endif
}

int native_sdk_windows_set_webview_zoom(Host *host, uint64_t window_id, const char *label, size_t label_len, double zoom) {
#if !NATIVE_SDK_HAS_WEBVIEW2
    (void)host;
    (void)window_id;
    (void)label;
    (void)label_len;
    (void)zoom;
    return 0;
#else
    if (!host || label_len == 0 || zoom < 0.25 || zoom > 5.0) return 0;
    std::string label_string = slice(label, label_len);
    if (label_string == "main") return 0;
    auto found = host->webviews.find(webViewKey(window_id, label_string));
    if (found == host->webviews.end() || !found->second.hwnd) return 0;
    found->second.zoom = zoom;
    if (found->second.controller) {
        found->second.controller->put_ZoomFactor(zoom);
    }
    return 1;
#endif
}

int native_sdk_windows_set_webview_layer(Host *host, uint64_t window_id, const char *label, size_t label_len, int layer) {
    if (!host || label_len == 0) return 0;
    std::string label_string = slice(label, label_len);
    /* The window WebView participates in the same layer channel as the
     * child views (it lives in the webviews map under "main" with layer 0
     * and creation order 0, so it stays bottom-most until an app sinks it
     * under — or floats it over — sibling views). */
    auto found = host->webviews.find(webViewKey(window_id, label_string));
    if (found == host->webviews.end() || !found->second.hwnd) return 0;
    found->second.layer = layer;
    applyChildWebViewLayer(host, window_id, label_string);
    return 1;
}

int native_sdk_windows_close_webview(Host *host, uint64_t window_id, const char *label, size_t label_len) {
    if (!host || label_len == 0) return 0;
    std::string label_string = slice(label, label_len);
    if (label_string == "main") return 0;
    auto found = host->webviews.find(webViewKey(window_id, label_string));
    if (found == host->webviews.end()) return 0;
    endViewDownloads(host, window_id, label_string, kWebViewDownloadCancelled);
#if NATIVE_SDK_HAS_WEBVIEW2
    cancelViewResources(host, found->second);
    if (found->second.controller) found->second.controller->Close();
#endif
    if (found->second.hwnd) DestroyWindow(found->second.hwnd);
    host->webviews.erase(found);
    syncTopResizeStrip(host, window_id);
    return 1;
}

// The content's length (past `buffer_len` when it does not fit), 0 when
// the clipboard holds nothing in the format, or kClipboardReadFailed when
// the clipboard could not be read.
size_t native_sdk_windows_clipboard_read_data(Host *host, const char *mime_type, size_t mime_type_len, char *buffer, size_t buffer_len) {
    UINT format = clipboardFormatForMime(mime_type, mime_type_len);
    if (!format || !buffer || buffer_len == 0) return 0;
    // Nothing in this format is an empty read, and asking needs no open.
    if (!IsClipboardFormatAvailable(format)) return 0;
    if (!openClipboardForHost(host)) return kClipboardReadFailed;
    HANDLE handle = GetClipboardData(format);
    if (!handle) {
        // Still advertised means its owner did not deliver it (a delayed
        // render from a process that exited or failed); gone in the
        // meantime means the clipboard changed under us and is empty.
        const bool advertised = IsClipboardFormatAvailable(format) != 0;
        CloseClipboard();
        return advertised ? kClipboardReadFailed : 0;
    }
    void *locked = GlobalLock(handle);
    if (!locked) {
        CloseClipboard();
        return kClipboardReadFailed;
    }
    std::string bytes;
    if (format == CF_UNICODETEXT) {
        const wchar_t *wide_text = static_cast<const wchar_t *>(locked);
        size_t wide_limit = GlobalSize(handle) / sizeof(wchar_t);
        bytes = narrow(std::wstring(wide_text, boundedWideLen(wide_text, wide_limit)));
    } else {
        const char *data = static_cast<const char *>(locked);
        size_t data_len = GlobalSize(handle);
        if (data_len > 0 && data[data_len - 1] == '\0') data_len--;
        bytes.assign(data, data_len);
        if (format == htmlClipboardFormat()) bytes = extractHtmlClipboardFragment(bytes);
    }
    size_t copied = copyBytesToBuffer(buffer, buffer_len, bytes);
    GlobalUnlock(handle);
    CloseClipboard();
    return copied;
}

// 1 when written, 0 for a format this host does not take, -1 when the
// clipboard could not be written.
int native_sdk_windows_clipboard_write_data(Host *host, const char *mime_type, size_t mime_type_len, const char *bytes, size_t bytes_len) {
    UINT format = clipboardFormatForMime(mime_type, mime_type_len);
    if (!format || (!bytes && bytes_len > 0)) return 0;
    if (!openClipboardForHost(host)) return -1;
    EmptyClipboard();

    HGLOBAL handle = nullptr;
    if (format == CF_UNICODETEXT) {
        std::wstring wide = widen(slice(bytes, bytes_len));
        size_t byte_count = (wide.size() + 1) * sizeof(wchar_t);
        handle = GlobalAlloc(GMEM_MOVEABLE, byte_count);
        if (handle) {
            wchar_t *dest = static_cast<wchar_t *>(GlobalLock(handle));
            if (wide.size() > 0) memcpy(dest, wide.data(), wide.size() * sizeof(wchar_t));
            dest[wide.size()] = L'\0';
            GlobalUnlock(handle);
        }
    } else {
        std::string payload = format == htmlClipboardFormat()
            ? htmlClipboardPayload(slice(bytes, bytes_len))
            : slice(bytes, bytes_len);
        handle = GlobalAlloc(GMEM_MOVEABLE, payload.size() + 1);
        if (handle) {
            char *dest = static_cast<char *>(GlobalLock(handle));
            if (payload.size() > 0) memcpy(dest, payload.data(), payload.size());
            dest[payload.size()] = '\0';
            GlobalUnlock(handle);
        }
    }

    int status = -1;
    if (handle) {
        if (SetClipboardData(format, handle)) {
            status = 1;
            handle = nullptr;
        }
    }
    if (handle) GlobalFree(handle);
    CloseClipboard();
    return status;
}

/* Audio entry points (see the audio section above). All loop-thread
 * only, like every other service call: the runtime dispatches them from
 * inside the message loop's event callback. */

int native_sdk_windows_audio_load(Host *host, const char *path, size_t path_len) {
    if (!host) return 2;
    return audioLoadPathInternal(host, slice(path, path_len));
}

int native_sdk_windows_audio_load_url(Host *host, const char *url, size_t url_len, const char *cache_path, size_t cache_path_len, uint64_t expected_bytes) {
    if (!host) return 2;
    return audioLoadUrlInternal(host, slice(url, url_len), slice(cache_path, cache_path_len), expected_bytes);
}

int native_sdk_windows_audio_play(Host *host) {
    if (!host || !host->audio.active) return 0;
    AudioState &audio = host->audio;
    audio.playing = true;
    if (audio.ready) {
        audioStartTransport(host, false, 0);
    } else {
        /* Applied at topology ready; readiness and stalls report
         * through the event stream, so play always "applies" — the
         * same asynchronous-by-nature contract as a macOS stream. */
        audio.pending_play = true;
    }
    audioStartPositionTimer(host);
    /* Spectrum capture follows the transport intent: it comes up here
     * (loopback packets begin once the session actually renders) and
     * retires at pause/stop/teardown. */
    audioSpectrumStartCapture(host);
    return 1;
}

int native_sdk_windows_audio_pause(Host *host) {
    if (!host || !host->audio.active) return 0;
    AudioState &audio = host->audio;
    audio.playing = false;
    audio.pending_play = false;
    if (audio.ready && audio.session) audio.session->Pause();
    audioStopPositionTimer(host);
    audioSpectrumStopCapture(host);
    return 1;
}

int native_sdk_windows_audio_stop(Host *host) {
    if (!host) return 0;
    const int had_player = host->audio.active ? 1 : 0;
    /* Replacement or explicit stop: the cache download dies with the
     * playback (its next play streams and fills again). */
    audioReleaseSession(host, true);
    return had_player;
}

int native_sdk_windows_audio_seek(Host *host, uint64_t position_ms) {
    if (!host || !host->audio.active) return 0;
    AudioState &audio = host->audio;
    if (audio.duration_ms > 0 && position_ms > audio.duration_ms) position_ms = audio.duration_ms;
    if (audio.ready) {
        audioStartTransport(host, true, position_ms);
    } else {
        audio.has_pending_seek = true;
        audio.pending_seek_ms = position_ms;
    }
    return 1;
}

int native_sdk_windows_audio_set_volume(Host *host, double volume) {
    if (!host || !host->audio.active) return 0;
    host->audio.volume = (float)volume;
    if (host->audio.ready) audioApplyVolume(host);
    return 1;
}

/* Whether process-scoped loopback capture — the spectrum analysis feed —
 * can be activated on this OS. Answered by the cached live probe (one
 * real activation attempt, see audioSpectrumSupported), never a version
 * sniff. */
int native_sdk_windows_audio_spectrum_supported(Host *host) {
    if (!host) return 0;
    return audioSpectrumSupported() ? 1 : 0;
}

int native_sdk_windows_audio_capture_start(Host *host, int source, uint32_t sample_rate,
        uint8_t channels, AudioCapturePush push_fn, void *push_context) {
    if (!host || source < 0 || source > 1 || !push_fn ||
        (sample_rate != 16000 && sample_rate != 24000 && sample_rate != 48000) ||
        (channels != 1 && channels != 2)) return 0;
    audioCaptureStop(host, source);
    AudioCaptureState &state = host->captures[source];
    state.shared = std::make_shared<AudioCaptureShared>();
    state.shared->source = source;
    state.shared->sample_rate = sample_rate;
    state.shared->channels = channels;
    state.shared->push = push_fn;
    state.shared->context = push_context;
    try {
        state.worker = std::thread(audioCaptureThread, state.shared);
    } catch (...) {
        state.shared.reset();
        return 0;
    }
    return 1;
}

int native_sdk_windows_audio_capture_stop(Host *host, int source) {
    if (!host || source < 0 || source > 1) return 0;
    audioCaptureStop(host, source);
    return 1;
}

}
