/* The notification-area icon against the production Windows host:
 *
 *  window     The icon's owner is the host's own hidden top-level window:
 *             not message-only (those miss the TaskbarCreated broadcast),
 *             never visible, off the taskbar.
 *  events     Version-4 callbacks: a click arrives as the raw mouse
 *             messages plus NIN_SELECT, a right click as WM_RBUTTONUP plus
 *             WM_CONTEXTMENU. Only the semantic events act, once each:
 *             activation then the menu's open hook, Alt+click the
 *             alternate activation alone, the context menu the open hook.
 *             With no app window open (the harness opens none), commands
 *             name window 1.
 *  shell      With a notification area on this desktop: the shell finds
 *             the icon under the tray window, so no app window's close
 *             can take it away; it comes back when Explorer's
 *             TaskbarCreated arrives after the icon was dropped, takes
 *             live updates (the shell's answers cannot tell a hidden icon
 *             from a shown one, so only acceptance is checked), and is
 *             gone after removal. Without a notification area (no
 *             Shell_TrayWnd) these checks are skipped and said so.
 *  updates    With build.zig's PNG as the icon, 500 tooltip updates keep
 *             the icon the tray loaded (no read or decode per update),
 *             gain no GDI or USER objects, and leave the icon showing.
 *
 * Nothing opens a menu here: the tray has no rows, so the menu path stops
 * after its open hook. */
#include "webview2_host.cpp"

#include <vector>

namespace {

const char *step = "window";
Host *host = nullptr;
/* argv[1]: a PNG for the tray, so the icon goes through WIC. */
const char *icon_path = "";

struct SeenCommand {
    std::string name;
    uint64_t window_id;
};
std::vector<SeenCommand> seen;

void require(bool condition, const char *message) {
    if (condition) return;
    fprintf(stderr, "FAIL (%s): %s\n", step, message);
    ExitProcess(1);
}

void record(void *, const WindowsEvent *event) {
    if (event->kind != kTrayCommand) return;
    seen.push_back({ std::string(event->command_name, event->command_name_len), event->window_id });
}

void sendTrayEvent(UINT tray_event) {
    SendMessageW(host->tray_window, kNotificationCallbackMessage, MAKEWPARAM(40, 50), MAKELPARAM(tray_event, 1));
}

bool sawOnly(std::initializer_list<const char *> names) {
    if (seen.size() != names.size()) return false;
    size_t index = 0;
    for (const char *name : names) {
        if (seen[index].name != name || seen[index].window_id != 1) return false;
        ++index;
    }
    return true;
}

void setAltDown(bool down) {
    BYTE keys[256] = {};
    require(GetKeyboardState(keys) != 0, "read the keyboard state");
    keys[VK_MENU] = down ? 0x80 : 0;
    require(SetKeyboardState(keys) != 0, "set the keyboard state");
}

bool iconPresent() {
    NOTIFYICONIDENTIFIER identifier = {};
    identifier.cbSize = sizeof(identifier);
    identifier.hWnd = host->tray_window;
    identifier.uID = 1;
    RECT rect = {};
    return SUCCEEDED(Shell_NotifyIconGetRect(&identifier, &rect));
}

int createTray(int visible) {
    return native_sdk_windows_create_tray(host, icon_path, strlen(icon_path), "Tray Test", 9, visible,
        "tray.activate", 13, "tray.alternate", 14, "tray.open", 9);
}

int updateTray(const char *tooltip, int visible) {
    return native_sdk_windows_update_tray_shell(host, icon_path, strlen(icon_path), tooltip, strlen(tooltip), visible,
        "tray.activate", 13, "tray.alternate", 14, "tray.open", 9);
}

}  // namespace

int main(int argc, char **argv) {
    if (argc > 1) icon_path = argv[1];
    host = native_sdk_windows_create(
        "tray-test", 9, "Tray Test", 9,
        "dev.native-sdk.tray-test", sizeof("dev.native-sdk.tray-test") - 1,
        nullptr, 0, "main", 4, 0, 0, 320, 240,
        0, 0, 0, 1, 0, 0, 0, 2, 0);
    require(host != nullptr, "create host");
    host->callback = record;
    const bool shell = FindWindowW(L"Shell_TrayWnd", nullptr) != nullptr;

    const int created = createTray(1);
    require(!shell || created == 1, "create the tray icon");
    HWND tray = host->tray_window;
    require(tray != nullptr, "the tray window exists");
    require(GetAncestor(tray, GA_PARENT) == GetDesktopWindow(), "the tray window is top-level, not message-only");
    require(!IsWindowVisible(tray), "the tray window stays hidden");
    require((GetWindowLongPtrW(tray, GWL_EXSTYLE) & WS_EX_TOOLWINDOW) != 0, "the tray window stays off the taskbar");

    step = "events";
    // Without a notification area the icon was not added; the callbacks
    // are still the host's to decode.
    host->tray_active = true;
    sendTrayEvent(WM_LBUTTONDOWN);
    sendTrayEvent(WM_LBUTTONUP);
    require(seen.empty(), "raw left-button messages do nothing");
    sendTrayEvent(NIN_SELECT);
    require(sawOnly({ "tray.activate", "tray.open" }), "a click activates once, then opens the menu once");
    seen.clear();
    sendTrayEvent(WM_RBUTTONDOWN);
    sendTrayEvent(WM_RBUTTONUP);
    require(seen.empty(), "raw right-button messages do nothing");
    sendTrayEvent(WM_CONTEXTMENU);
    require(sawOnly({ "tray.open" }), "a right click opens the menu once");
    seen.clear();
    sendTrayEvent(NIN_KEYSELECT);
    require(sawOnly({ "tray.activate", "tray.open" }), "Enter on the focused icon activates once");
    seen.clear();
    setAltDown(true);
    sendTrayEvent(NIN_SELECT);
    setAltDown(false);
    require(sawOnly({ "tray.alternate" }), "Alt+click runs only the alternate activation");
    seen.clear();
    host->tray_active = created == 1;

    step = "shell";
    if (!shell) {
        fprintf(stderr, "tray-test: no notification area on this desktop; skipping the shell checks\n");
    } else {
        require(iconPresent(), "the shell finds the icon under the tray window");

        NOTIFYICONDATAW dropped = notificationIconData(host);
        require(Shell_NotifyIconW(NIM_DELETE, &dropped) != 0, "drop the icon as an Explorer restart does");
        require(!iconPresent(), "the icon is gone");
        SendMessageW(tray, taskbarCreatedMessage(), 0, 0);
        require(iconPresent(), "TaskbarCreated adds the icon again");
        SendMessageW(tray, taskbarCreatedMessage(), 0, 0);
        require(iconPresent(), "a TaskbarCreated that dropped nothing keeps one icon");

        require(updateTray("Updated", 1) == 1, "update the tooltip live");
        require(updateTray("Hidden", 0) == 1, "the shell accepts hiding the icon");
        require(!host->tray_visible, "the host records the icon as hidden");
        require(updateTray("Shown", 1) == 1, "the shell accepts showing the icon again");
        require(iconPresent(), "the icon is still registered");

        // Tooltip updates reuse the icon the tray loaded: the same handle,
        // no file read or WIC decode, and no GDI or USER objects gained.
        step = "updates";
        const HICON loaded = host->notification_icon;
        require(*icon_path == 0 || loaded != nullptr, "the tray loaded its PNG");
        const DWORD gdi_before = GetGuiResources(GetCurrentProcess(), GR_GDIOBJECTS);
        const DWORD user_before = GetGuiResources(GetCurrentProcess(), GR_USEROBJECTS);
        char tooltip[32];
        for (int update = 0; update < 500; ++update) {
            snprintf(tooltip, sizeof(tooltip), "Update %d", update);
            require(updateTray(tooltip, 1) == 1, "the shell accepts a tooltip update");
            require(host->notification_icon == loaded, "a tooltip update keeps the loaded icon");
        }
        const DWORD gdi_after = GetGuiResources(GetCurrentProcess(), GR_GDIOBJECTS);
        const DWORD user_after = GetGuiResources(GetCurrentProcess(), GR_USEROBJECTS);
        fprintf(stderr, "tray-test: 500 tooltip updates: GDI %lu -> %lu, USER %lu -> %lu\n", gdi_before, gdi_after, user_before, user_after);
        require(gdi_after == gdi_before && user_after == user_before, "tooltip updates allocate no GDI or USER objects");
        require(iconPresent(), "the icon still shows after the updates");

        step = "shell";
        native_sdk_windows_remove_tray(host);
        require(!iconPresent(), "removal takes the icon away");
        require(updateTray("Gone", 1) == 0, "a removed tray takes no updates");
        require(IsWindow(tray) != 0, "the tray window waits for the host");
    }

    step = "teardown";
    native_sdk_windows_destroy(host);
    require(IsWindow(tray) == 0, "destroying the host destroys the tray window");
    fprintf(stderr, "tray-test: all steps passed\n");
    return 0;
}
