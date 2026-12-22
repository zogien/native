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
 *  rows       The popup menu rows the SDK draws (the tray's and the app's
 *             context menus share them), built as for a real menu and
 *             drawn into a bitmap through both owner windows' procedures:
 *             sizes at 100% and 150%, a long label clear of its
 *             shortcut, `&` shown once while the menu item
 *             keeps its string, no hover on a disabled row, someone else's
 *             item left alone, stock rows under high contrast, and no GDI
 *             or USER objects gained by 200 menus.
 *
 * Nothing opens a menu here: the tray has no rows of its own, so the menu
 * path stops after its open hook. */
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

/* A top-down 32-bit bitmap to draw one row into. */
struct Canvas {
    int width;
    int height;
    HDC dc = CreateCompatibleDC(nullptr);
    HBITMAP bitmap = nullptr;
    HGDIOBJ previous = nullptr;
    uint32_t *pixels = nullptr;

    Canvas(int width_in, int height_in) : width(width_in), height(height_in) {
        BITMAPINFO info = {};
        info.bmiHeader.biSize = sizeof(info.bmiHeader);
        info.bmiHeader.biWidth = width;
        info.bmiHeader.biHeight = -height;
        info.bmiHeader.biPlanes = 1;
        info.bmiHeader.biBitCount = 32;
        bitmap = CreateDIBSection(dc, &info, DIB_RGB_COLORS, reinterpret_cast<void **>(&pixels), nullptr, 0);
        require(bitmap != nullptr, "create a bitmap");
        previous = SelectObject(dc, bitmap);
    }
    ~Canvas() {
        SelectObject(dc, previous);
        DeleteObject(bitmap);
        DeleteDC(dc);
    }
    std::vector<uint32_t> snapshot() {
        GdiFlush();
        std::vector<uint32_t> copy(pixels, pixels + static_cast<size_t>(width) * height);
        for (uint32_t &pixel : copy) pixel &= 0xffffff;
        return copy;
    }
};

/* Row 1 has a literal `&` and a shortcut, row 3 is disabled. */
std::vector<PopupMenuRow> testRows() {
    return {
        { 11, L"Open", true, false },
        { 12, L"R&&D\tCtrl+D", true, false },
        { 0, L"", true, true },
        { 13, L"Up to date", false, false },
    };
}

std::vector<uint32_t> drawRow(const PopupMenu &menu, size_t index, UINT state, WNDPROC procedure) {
    const PopupMenuRow &row = menu.rows[index];
    Canvas canvas(row.size.cx, row.size.cy);
    DRAWITEMSTRUCT draw = {};
    draw.CtlType = ODT_MENU;
    draw.itemID = row.command_id;
    draw.itemAction = ODA_DRAWENTIRE;
    draw.itemState = state;
    draw.hwndItem = reinterpret_cast<HWND>(menu.handle);
    draw.hDC = canvas.dc;
    draw.rcItem = { 0, 0, row.size.cx, row.size.cy };
    draw.itemData = reinterpret_cast<ULONG_PTR>(&row);
    require(procedure(host->tray_window, WM_DRAWITEM, 0, reinterpret_cast<LPARAM>(&draw)) == TRUE, "the owner window draws the row");
    return canvas.snapshot();
}

/* The menu's own label, as DrawText shows `literal` with no `&` handling. */
bool labelReads(const PopupMenu &menu, size_t index, const wchar_t *literal, WNDPROC procedure) {
    const PopupMenuRow &row = menu.rows[index];
    const int inset = MulDiv(kPopupMenuTextInset, static_cast<int>(menu.look.dpi), 96);
    Canvas canvas(row.size.cx, row.size.cy);
    RECT rect = { 0, 0, row.size.cx, row.size.cy };
    FillRect(canvas.dc, &rect, menu.background);
    rect.left = inset;
    HGDIOBJ previous = SelectObject(canvas.dc, menu.font);
    SetBkMode(canvas.dc, TRANSPARENT);
    SetTextColor(canvas.dc, greyLevel(popupMenuColors(menu.look).text));
    DrawTextW(canvas.dc, literal, -1, &rect, DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX);
    SelectObject(canvas.dc, previous);
    const std::vector<uint32_t> expected = canvas.snapshot();
    const std::vector<uint32_t> drawn = drawRow(menu, index, 0, procedure);
    /* The left half: the shortcut sits at the right edge. */
    for (int y = 0; y < canvas.height; ++y) {
        for (int x = 0; x < canvas.width / 2; ++x) {
            const size_t at = static_cast<size_t>(y) * canvas.width + x;
            if (expected[at] != drawn[at]) return false;
        }
    }
    return true;
}

/* A label wider than the minimum row: the row grows until label, gap and
 * shortcut fit between the text insets. */
void checkLongRow(UINT dpi, WNDPROC procedure) {
    const std::unique_ptr<PopupMenu> menu = buildPopupMenu({ { 14, L"Benachrichtigungseinstellungen anzeigen\tCtrl+Shift+U" } }, { dpi, false, false });
    require(menu != nullptr, "build a menu with a long row");
    host->popup_menu = menu.get();
    const std::vector<uint32_t> drawn = drawRow(*menu, 0, 0, procedure);
    host->popup_menu = nullptr;
    const int width = menu->rows[0].size.cx;
    const uint32_t background = greyLevel(kPopupMenuLight.background);
    int first = -1;
    int last = -1;
    int widest_gap = 0;
    for (int x = 0; x < width; ++x) {
        bool ink = false;
        for (size_t at = x; at < drawn.size(); at += width) ink = ink || drawn[at] != background;
        if (!ink) continue;
        if (first < 0) first = x;
        else widest_gap = std::max(widest_gap, x - last - 1);
        last = x;
    }
    /* Glyphs may reach a pixel or two past their advance. */
    const int slack = MulDiv(3, dpi, 96);
    const int inset = MulDiv(kPopupMenuTextInset, dpi, 96);
    require(width > MulDiv(kPopupMenuMinWidth, dpi, 96), "a long label widens the row");
    require(first >= inset - slack && first <= inset + slack, "the label starts at the text inset");
    require(last >= width - inset - 2 * slack && last <= width - inset + slack, "the shortcut ends at the text inset");
    require(widest_gap >= MulDiv(kPopupMenuShortcutGap, dpi, 96) - slack, "the label stays clear of the shortcut");
}

UINT itemType(const PopupMenu &menu, UINT index) {
    MENUITEMINFOW info = {};
    info.cbSize = sizeof(info);
    info.fMask = MIIM_FTYPE;
    require(GetMenuItemInfoW(menu.handle, index, TRUE, &info) != 0, "read a menu item");
    return info.fType;
}

std::wstring itemString(const PopupMenu &menu, UINT index) {
    wchar_t text[64] = {};
    GetMenuStringW(menu.handle, index, text, 64, MF_BYPOSITION);
    return text;
}

void checkRowsAt(UINT dpi, bool dark, WNDPROC procedure) {
    const std::unique_ptr<PopupMenu> menu = buildPopupMenu(testRows(), { dpi, dark, false });
    require(menu != nullptr, "build a menu");
    host->popup_menu = menu.get();
    const LONG heights[] = { MulDiv(32, dpi, 96), MulDiv(32, dpi, 96), MulDiv(9, dpi, 96), MulDiv(32, dpi, 96) };
    for (UINT index = 0; index < 4; ++index) {
        MEASUREITEMSTRUCT measure = {};
        measure.CtlType = ODT_MENU;
        measure.itemData = reinterpret_cast<ULONG_PTR>(&menu->rows[index]);
        require(procedure(host->tray_window, WM_MEASUREITEM, 0, reinterpret_cast<LPARAM>(&measure)) == TRUE, "the owner window measures the row");
        require(measure.itemHeight == static_cast<UINT>(heights[index]), "the row has its height at this DPI");
        require(measure.itemWidth == static_cast<UINT>(MulDiv(190, dpi, 96)), "short rows share the minimum width");
        require((itemType(*menu, index) & MFT_OWNERDRAW) != 0, "the row is owner-drawn");
    }
    require((itemType(*menu, 2) & MFT_SEPARATOR) != 0, "the separator stays a separator");

    require(itemString(*menu, 1) == L"R&&D\tCtrl+D", "the item keeps its string for the keyboard and screen readers");
    require(labelReads(*menu, 1, L"R&D", procedure), "a doubled & shows once");
    require(!labelReads(*menu, 1, L"R&&D", procedure), "a doubled & does not show twice");

    const PopupMenuColors &colors = popupMenuColors(menu->look);
    const std::vector<uint32_t> hovered = drawRow(*menu, 0, ODS_SELECTED, procedure);
    const LONG width = menu->rows[0].size.cx;
    const size_t hover_center = static_cast<size_t>(menu->rows[0].size.cy / 2) * width + width - 1 - MulDiv(kPopupMenuTextInset, dpi, 96);
    require(hovered[hover_center] == greyLevel(colors.hover), "an enabled row shows the hover");
    require(hovered[0] == greyLevel(colors.background), "the row keeps the menu's background around the hover");
    require((GetMenuState(menu->handle, 3, MF_BYPOSITION) & MF_GRAYED) != 0, "the disabled row cannot be picked");
    require(drawRow(*menu, 3, ODS_SELECTED | ODS_GRAYED, procedure) == drawRow(*menu, 3, ODS_GRAYED, procedure), "a disabled row shows no hover");

    MEASUREITEMSTRUCT foreign = {};
    foreign.CtlType = ODT_MENU;
    foreign.itemData = 1;
    require(!answerPopupMenuOwnerDraw(host, WM_MEASUREITEM, reinterpret_cast<LPARAM>(&foreign)), "another menu's item is not ours");
    host->popup_menu = nullptr;
}

void checkRows() {
    for (WNDPROC procedure : { trayWindowProc, windowProc }) {
        checkRowsAt(96, false, procedure);
        checkRowsAt(144, true, procedure);
    }
    checkLongRow(96, trayWindowProc);
    checkLongRow(144, trayWindowProc);

    const std::unique_ptr<PopupMenu> stock = buildPopupMenu(testRows(), { 96, false, true });
    require(stock != nullptr, "build a high contrast menu");
    MENUINFO info = {};
    info.cbSize = sizeof(info);
    info.fMask = MIM_BACKGROUND | MIM_STYLE;
    require(GetMenuInfo(stock->handle, &info) != 0 && info.hbrBack == nullptr && info.dwStyle == 0, "high contrast keeps the system menu's look");
    for (UINT index = 0; index < 4; ++index) {
        require((itemType(*stock, index) & MFT_OWNERDRAW) == 0, "high contrast leaves the rows to the system");
        require(itemString(*stock, index) == stock->rows[index].text, "high contrast rows carry the same strings");
    }

    const DWORD gdi_before = GetGuiResources(GetCurrentProcess(), GR_GDIOBJECTS);
    const DWORD user_before = GetGuiResources(GetCurrentProcess(), GR_USEROBJECTS);
    for (int open = 0; open < 200; ++open) {
        const std::unique_ptr<PopupMenu> menu = buildPopupMenu(testRows(), { 96, false, false });
        host->popup_menu = menu.get();
        for (size_t index = 0; index < menu->rows.size(); ++index) drawRow(*menu, index, ODS_SELECTED, trayWindowProc);
        host->popup_menu = nullptr;
    }
    const DWORD gdi_after = GetGuiResources(GetCurrentProcess(), GR_GDIOBJECTS);
    const DWORD user_after = GetGuiResources(GetCurrentProcess(), GR_USEROBJECTS);
    fprintf(stderr, "tray-test: 200 menus: GDI %lu -> %lu, USER %lu -> %lu\n", gdi_before, gdi_after, user_before, user_after);
    require(gdi_after == gdi_before && user_after == user_before, "menus free their GDI and USER objects");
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

    step = "rows";
    checkRows();

    step = "teardown";
    native_sdk_windows_destroy(host);
    require(IsWindow(tray) == 0, "destroying the host destroys the tray window");
    fprintf(stderr, "tray-test: all steps passed\n");
    return 0;
}
