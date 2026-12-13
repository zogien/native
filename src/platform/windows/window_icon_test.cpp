/* Window and tray icons against the production Windows host:
 *
 *   window-icon-test <icon_path> icon       the file loads
 *   window-icon-test <icon_path> none       the file is missing or
 *                                           unreadable, and the exe embeds
 *                                           no icon
 *   window-icon-test <icon_path> embedded   the file is missing, empty or
 *                                           unreadable, and the exe embeds
 *                                           the app icon
 *
 * build.zig runs it with a PNG, an .ico, a missing path, a file that is
 * not an image, and a relative path both from the working directory and
 * from a packaged layout (bin\ beside resources\); and, built a second
 * time with the resources every app build embeds (addWindowsResources),
 * with a missing, an empty and an unreadable path, and with a PNG of
 * its own that differs from the embedded icon. Each step checks the
 * icons Windows draws for Alt+Tab and the taskbar preview (WM_GETICON):
 *
 *  resources  The plain build embeds no icon; the resource build embeds
 *             icon group 1 and the version information build.zig names.
 *  startup    The startup window has icon_path at its DPI's large and
 *             small sizes (over an embedded icon too), the embedded icon
 *             when the file cannot be loaded, or no icon when the exe
 *             embeds none either.
 *  tray       The tray reads icon_path the same way (a PNG included),
 *             falls back to the embedded icon, and only without one to
 *             the shared system default. It loads once per path, size
 *             and file version: later shell updates reuse the icon
 *             without new GDI or USER objects, another path or a
 *             rewritten file hands the old icon back to destroy, and
 *             removing the tray destroys the host's icon but never the
 *             shared default.
 *  dpi        WM_DPICHANGED hands the icons over again.
 *  second     A window opened later at the same DPI shares the handles.
 *  teardown   Destroying the host releases the icons.
 *
 * A watchdog names the step that stalled. */
#include "webview2_host.cpp"

namespace {

enum class Expect { icon, none, embedded };

std::atomic<const char *> step{"startup"};
Host *fixture = nullptr;
Expect expect = Expect::none;
bool expect_icon = false;
bool embeds_icon = false;
HICON startup_large = nullptr;
HICON startup_small = nullptr;
bool checked = false;

const char *expectName() {
    switch (expect) {
    case Expect::icon: return "icon";
    case Expect::none: return "none";
    case Expect::embedded: return "embedded";
    }
    return "?";
}

void require(bool condition, const char *message) {
    if (condition) return;
    fprintf(stderr, "FAIL (%s, %s): %s\n", expectName(), step.load(), message);
    ExitProcess(1);
}

/* The version information build.zig gives the resource build. */
const wchar_t kProductName[] = L"图标测试 \"Icon\" Test";
const wchar_t kVersion[] = L"1.2.3-test.4";
const wchar_t kOriginalFilename[] = L"windows-window-icon-resource-test.exe";
const wchar_t kCompanyName[] = L"图标测试公司 \"Co\" \\ Ltd.";

std::wstring versionString(const std::vector<uint8_t> &data, const wchar_t *key) {
    std::wstring query = std::wstring(L"\\StringFileInfo\\040904b0\\") + key;
    wchar_t *text = nullptr;
    UINT length = 0;
    if (!VerQueryValueW(data.data(), query.c_str(), reinterpret_cast<void **>(&text), &length) || !text) return std::wstring();
    return std::wstring(text);
}

void checkResources() {
    step.store("resources");
    embeds_icon = FindResourceW(nullptr, MAKEINTRESOURCEW(1), MAKEINTRESOURCEW(14) /* RT_GROUP_ICON */) != nullptr;
    if (expect == Expect::none) require(!embeds_icon, "the plain harness embeds no icon");
    if (expect == Expect::embedded) require(embeds_icon, "the exe embeds icon group 1");
    if (!embeds_icon) return;
    wchar_t path[MAX_PATH] = {};
    require(GetModuleFileNameW(nullptr, path, MAX_PATH) > 0, "the exe's own path");
    DWORD ignored = 0;
    const DWORD size = GetFileVersionInfoSizeW(path, &ignored);
    require(size > 0, "the exe carries version information");
    std::vector<uint8_t> data(size);
    require(GetFileVersionInfoW(path, 0, size, data.data()) != 0, "read the version information");
    VS_FIXEDFILEINFO *fixed = nullptr;
    UINT fixed_length = 0;
    require(VerQueryValueW(data.data(), L"\\", reinterpret_cast<void **>(&fixed), &fixed_length) != 0 && fixed, "the fixed version block");
    require(fixed->dwFileVersionMS == MAKELONG(2, 1) && fixed->dwFileVersionLS == MAKELONG(0, 3), "FILEVERSION is 1.2.3.0");
    require(fixed->dwProductVersionMS == MAKELONG(2, 1) && fixed->dwProductVersionLS == MAKELONG(0, 3), "PRODUCTVERSION is 1.2.3.0");
    require(versionString(data, L"FileDescription") == kProductName, "FileDescription is the display name, non-ASCII and quotes intact");
    require(versionString(data, L"ProductName") == kProductName, "ProductName is the display name");
    require(versionString(data, L"FileVersion") == kVersion, "FileVersion is the manifest version as written");
    require(versionString(data, L"ProductVersion") == kVersion, "ProductVersion is the manifest version as written");
    require(versionString(data, L"OriginalFilename") == kOriginalFilename, "OriginalFilename is the exe's file name");
    require(versionString(data, L"CompanyName") == kCompanyName, "CompanyName is the manifest's publisher, non-ASCII, quotes and backslash intact");
}

/* Whether two icons draw the same color pixels at the same size. */
bool sameIconPixels(HICON left, HICON right) {
    auto pixels = [](HICON icon, std::vector<uint8_t> *out, int *width) {
        ICONINFO info = {};
        if (!GetIconInfo(icon, &info)) return false;
        HBITMAP color = info.hbmColor ? info.hbmColor : info.hbmMask;
        BITMAP bitmap = {};
        bool ok = GetObjectW(color, sizeof(bitmap), &bitmap) != 0;
        if (ok) {
            *width = bitmap.bmWidth;
            BITMAPINFO header = {};
            header.bmiHeader.biSize = sizeof(header.bmiHeader);
            header.bmiHeader.biWidth = bitmap.bmWidth;
            header.bmiHeader.biHeight = -bitmap.bmHeight;
            header.bmiHeader.biPlanes = 1;
            header.bmiHeader.biBitCount = 32;
            header.bmiHeader.biCompression = BI_RGB;
            out->assign(static_cast<size_t>(bitmap.bmWidth) * static_cast<size_t>(bitmap.bmHeight) * 4, 0);
            HDC dc = GetDC(nullptr);
            ok = GetDIBits(dc, color, 0, static_cast<UINT>(bitmap.bmHeight), out->data(), &header, DIB_RGB_COLORS) == bitmap.bmHeight;
            ReleaseDC(nullptr, dc);
        }
        if (info.hbmColor) DeleteObject(info.hbmColor);
        if (info.hbmMask) DeleteObject(info.hbmMask);
        return ok;
    };
    std::vector<uint8_t> left_pixels;
    std::vector<uint8_t> right_pixels;
    int left_width = 0;
    int right_width = 0;
    if (!pixels(left, &left_pixels, &left_width) || !pixels(right, &right_pixels, &right_width)) return false;
    return left_width == right_width && left_pixels == right_pixels;
}

/* The embedded icon at `size`, compared and released. */
bool isEmbeddedIcon(HICON icon, int size) {
    HICON embedded = loadEmbeddedIcon(size);
    if (!embedded) return false;
    const bool same = sameIconPixels(icon, embedded);
    DestroyIcon(embedded);
    return same;
}

HWND appWindow(uint64_t window_id) {
    auto found = fixture->windows.find(window_id);
    return found == fixture->windows.end() ? nullptr : found->second.hwnd;
}

HICON windowIcon(HWND hwnd, WPARAM which) {
    return reinterpret_cast<HICON>(SendMessageW(hwnd, WM_GETICON, which, 0));
}

int iconWidth(HICON icon) {
    ICONINFO info = {};
    if (!GetIconInfo(icon, &info)) return -1;
    BITMAP bitmap = {};
    const int width = GetObjectW(info.hbmColor ? info.hbmColor : info.hbmMask, sizeof(bitmap), &bitmap) ? bitmap.bmWidth : -1;
    if (info.hbmColor) DeleteObject(info.hbmColor);
    if (info.hbmMask) DeleteObject(info.hbmMask);
    return width;
}

void CALLBACK check(HWND, UINT, UINT_PTR timer, DWORD) {
    KillTimer(nullptr, timer);
    if (checked) return;
    checked = true;

    HWND startup = appWindow(1);
    require(startup != nullptr, "the startup window exists");
    const UINT dpi = dpiForWindow(startup);
    startup_large = windowIcon(startup, ICON_BIG);
    startup_small = windowIcon(startup, ICON_SMALL);
    if (!expect_icon) {
        require(startup_large == nullptr && startup_small == nullptr, "a file that cannot be loaded leaves the window without an icon");
    } else {
        require(startup_large != nullptr && startup_small != nullptr, "both icon sizes are set");
        require(iconWidth(startup_large) == systemMetricForDpi(SM_CXICON, dpi), "the large icon has the DPI's large-icon size");
        require(iconWidth(startup_small) == systemMetricForDpi(SM_CXSMICON, dpi), "the small icon has the DPI's small-icon size");
        if (expect == Expect::embedded) {
            require(isEmbeddedIcon(startup_large, systemMetricForDpi(SM_CXICON, dpi)), "the large icon is the embedded app icon");
            require(isEmbeddedIcon(startup_small, systemMetricForDpi(SM_CXSMICON, dpi)), "the small icon is the embedded app icon");
        } else if (embeds_icon) {
            require(!isEmbeddedIcon(startup_large, systemMetricForDpi(SM_CXICON, dpi)), "icon_path wins over the embedded icon (large)");
            require(!isEmbeddedIcon(startup_small, systemMetricForDpi(SM_CXSMICON, dpi)), "icon_path wins over the embedded icon (small)");
        }
    }

    step.store("tray");
    {
        const HICON system_default = LoadIconW(nullptr, MAKEINTRESOURCEW(32512));
        HICON retired = nullptr;
        HICON tray = loadNotificationIcon(fixture, &retired);
        require(tray != nullptr, "the tray always gets an icon");
        require(retired == nullptr, "the first load retires nothing");
        if (expect == Expect::none) {
            require(tray == system_default && fixture->notification_icon == nullptr, "without a readable file or an embedded icon the tray shows the shared system default");
        } else {
            require(tray != system_default && tray == fixture->notification_icon, "the tray loads the app icon (a PNG icon_path included) rather than the system default");
            if (expect == Expect::embedded) require(isEmbeddedIcon(tray, GetSystemMetrics(SM_CXSMICON)), "the tray falls back to the embedded app icon");
            if (expect == Expect::icon && embeds_icon) require(!isEmbeddedIcon(tray, GetSystemMetrics(SM_CXSMICON)), "the tray's icon_path wins over the embedded icon");
        }

        // A shell update for the same path and size (a tooltip change,
        // TaskbarCreated) neither reads nor decodes the file again.
        const DWORD gdi_before = GetGuiResources(GetCurrentProcess(), GR_GDIOBJECTS);
        const DWORD user_before = GetGuiResources(GetCurrentProcess(), GR_USEROBJECTS);
        for (int update = 0; update < 50; ++update) {
            require(loadNotificationIcon(fixture, &retired) == tray && retired == nullptr, "a shell update for the same path reuses the icon");
        }
        require(GetGuiResources(GetCurrentProcess(), GR_GDIOBJECTS) == gdi_before, "reused icons allocate no GDI objects");
        require(GetGuiResources(GetCurrentProcess(), GR_USEROBJECTS) == user_before, "reused icons allocate no USER objects");

        // Another path loads again and hands the old icon back for the
        // caller to destroy once the shell holds the new one; the shared
        // system default never comes back.
        fixture->tray_icon_path = "missing-tray-icon.png";
        HICON other = loadNotificationIcon(fixture, &retired);
        require(retired == (expect == Expect::none ? nullptr : tray), "a new path retires the icon it replaces");
        require(embeds_icon ? (other == fixture->notification_icon && isEmbeddedIcon(other, GetSystemMetrics(SM_CXSMICON))) : other == system_default,
            "a missing path falls back to the embedded icon, else the system default");
        if (retired) DestroyIcon(retired);
        fixture->tray_icon_path.clear();
        HICON back = loadNotificationIcon(fixture, &retired);
        require(back != nullptr && (expect == Expect::none ? back == system_default : back != system_default), "the app icon path loads again");
        if (retired) DestroyIcon(retired);

        // An app that redraws its icon into the same file gets the new
        // drawing at the next shell update: a changed write time or size
        // loads the file again.
        if (expect == Expect::icon) {
            const std::wstring source = iconFilePath(fixture->icon_path);
            const size_t dot = source.find_last_of(L'.');
            wchar_t temp_dir[MAX_PATH] = {};
            require(GetTempPathW(MAX_PATH, temp_dir) != 0, "the temp folder");
            const std::wstring copy = std::wstring(temp_dir) + L"native-sdk-tray-icon-" + std::to_wstring(GetCurrentProcessId()) +
                (dot == std::wstring::npos ? std::wstring(L".png") : source.substr(dot));
            require(CopyFileW(source.c_str(), copy.c_str(), FALSE) != 0, "copy the icon file");
            fixture->tray_icon_path = narrow(copy);
            HICON first = loadNotificationIcon(fixture, &retired);
            require(retired == back && first != back && first != system_default, "the copy loads as a new path");
            DestroyIcon(retired);
            require(loadNotificationIcon(fixture, &retired) == first && retired == nullptr, "an unchanged file is not read again");
            HANDLE file = CreateFileW(copy.c_str(), FILE_WRITE_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_EXISTING, 0, nullptr);
            require(file != INVALID_HANDLE_VALUE, "open the copy");
            FILETIME written = {};
            require(GetFileTime(file, nullptr, nullptr, &written) != 0, "read the copy's write time");
            ULARGE_INTEGER later = {};
            later.LowPart = written.dwLowDateTime;
            later.HighPart = written.dwHighDateTime;
            later.QuadPart += 36000000000ull; // one hour
            written.dwLowDateTime = later.LowPart;
            written.dwHighDateTime = later.HighPart;
            require(SetFileTime(file, nullptr, nullptr, &written) != 0, "rewrite the copy's write time");
            CloseHandle(file);
            HICON redrawn = loadNotificationIcon(fixture, &retired);
            require(retired == first && redrawn != nullptr && redrawn != first && redrawn != system_default, "a rewritten file loads again and retires the old icon");
            DestroyIcon(retired);
            require(loadNotificationIcon(fixture, &retired) == redrawn && retired == nullptr, "the rewritten file is then reused");
            DeleteFileW(copy.c_str());
            fixture->tray_icon_path.clear();
            back = loadNotificationIcon(fixture, &retired);
            require(retired == redrawn && back != system_default, "the app icon path loads again");
            DestroyIcon(retired);
        }

        // Removing the tray destroys the host's icon.
        HICON owned = fixture->notification_icon;
        native_sdk_windows_remove_tray(fixture);
        ICONINFO info = {};
        require(fixture->notification_icon == nullptr && !fixture->notification_icon_loaded, "removing the tray forgets the icon");
        require(owned == nullptr || !GetIconInfo(owned, &info), "removing the tray destroys the icon it loaded");
        require(GetIconInfo(system_default, &info) != 0, "the shared system default stays alive");
        if (info.hbmColor) DeleteObject(info.hbmColor);
        if (info.hbmMask) DeleteObject(info.hbmMask);
    }

    if (expect_icon) {
        step.store("dpi");
        SendMessageW(startup, WM_SETICON, ICON_BIG, 0);
        SendMessageW(startup, WM_SETICON, ICON_SMALL, 0);
        require(windowIcon(startup, ICON_BIG) == nullptr && windowIcon(startup, ICON_SMALL) == nullptr, "the icons were cleared");
        RECT frame = {};
        require(GetWindowRect(startup, &frame) != 0, "the startup window's frame");
        SendMessageW(startup, WM_DPICHANGED, MAKEWPARAM(dpi, dpi), reinterpret_cast<LPARAM>(&frame));
        require(windowIcon(startup, ICON_BIG) == startup_large && windowIcon(startup, ICON_SMALL) == startup_small, "a DPI change hands the icons over again");
    }

    step.store("second");
    require(native_sdk_windows_create_window(fixture, 2, "Second", 6, "second", 6, 0, 0, 200, 150, 0, 0, 0, 1, 0, 0, 0, 2, 0) == 1, "a second window opens");
    HWND second = appWindow(2);
    require(second != nullptr, "the second window exists");
    if (!expect_icon) {
        require(windowIcon(second, ICON_BIG) == nullptr && windowIcon(second, ICON_SMALL) == nullptr, "the second window has no icon either");
    } else if (dpiForWindow(second) == dpi) {
        require(windowIcon(second, ICON_BIG) == startup_large && windowIcon(second, ICON_SMALL) == startup_small, "windows at one DPI share the icons");
    } else {
        require(windowIcon(second, ICON_BIG) != nullptr && windowIcon(second, ICON_SMALL) != nullptr, "a window at another DPI gets its own icons");
    }

    step.store("teardown");
    native_sdk_windows_stop(fixture);
}

void event(void *, const WindowsEvent *incoming) {
    if (incoming->kind != kStart) return;
    require(SetTimer(nullptr, 0, 20, check) != 0, "check timer");
}

} // namespace

int main(int argc, char **argv) {
    if (argc != 3) {
        fprintf(stderr, "usage: window-icon-test <icon_path> icon|none|embedded\n");
        return 2;
    }
    if (strcmp(argv[2], "icon") == 0) {
        expect = Expect::icon;
    } else if (strcmp(argv[2], "none") == 0) {
        expect = Expect::none;
    } else if (strcmp(argv[2], "embedded") == 0) {
        expect = Expect::embedded;
    } else {
        fprintf(stderr, "usage: window-icon-test <icon_path> icon|none|embedded\n");
        return 2;
    }
    const char *icon_path = argv[1];
    expect_icon = expect != Expect::none;
    HANDLE done = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    require(done != nullptr, "watchdog event");
    std::thread watchdog([done] {
        if (WaitForSingleObject(done, 60000) != WAIT_OBJECT_0) {
            fprintf(stderr, "FAIL: stalled in %s\n", step.load());
            TerminateProcess(GetCurrentProcess(), 1);
        }
    });
    checkResources();
    step.store("startup");
    fixture = native_sdk_windows_create(
        "window-icon-test", 16, "Window Icon Test", 16,
        "dev.native-sdk.window-icon-test", sizeof("dev.native-sdk.window-icon-test") - 1,
        icon_path, strlen(icon_path), "main", 4, 0, 0, 320, 240,
        0, 0, 0, 1, 0, 0, 0, 2, 0);
    require(fixture != nullptr, "create host");
    native_sdk_windows_run(fixture, event, nullptr);
    require(checked, "the loop ran the checks");

    native_sdk_windows_destroy(fixture);
    if (expect_icon) {
        ICONINFO info = {};
        require(!GetIconInfo(startup_large, &info) && !GetIconInfo(startup_small, &info), "destroying the host releases the icons");
    }

    SetEvent(done);
    watchdog.join();
    CloseHandle(done);
    printf("PASS: Windows window icons (%s)\n", expectName());
    return 0;
}
