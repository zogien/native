/* The WebView2 version the Windows host reports, against a real (hidden)
 * WebView. The production host is compiled in:
 *
 *  1. Before any WebView exists, the host answers with what
 *     GetAvailableCoreWebView2BrowserVersionString finds for the
 *     environments it would create, and no WebView2 browser process has
 *     started for this process.
 *  2. The lookup honors the same overrides as environment creation:
 *     WEBVIEW2_BROWSER_EXECUTABLE_FOLDER naming no runtime gives an empty
 *     version, and naming the installed runtime's own version folder (a
 *     fixed-version layout) gives that folder's version. The WebView below
 *     is created from that folder too, when the machine-wide runtime's
 *     registry entry names it.
 *  3. Once the WebView's environment exists, the host answers with the
 *     environment's BrowserVersionString, and keeps answering with the
 *     running environment's version even when a fresh lookup would differ
 *     (an evergreen update installed while the app runs). A browser
 *     process now runs, so step 1's check could see one.
 *
 * A watchdog names the phase that stalled. */
#include "webview2_host.cpp"

#include <tlhelp32.h>

namespace {

enum Phase {
    kPhaseBeforeEngine,
    kPhaseFirstLoad,
    kPhaseDone,
};
const char *const kPhaseNames[] = {
    "reading the version before any WebView",
    "waiting for the first document",
    "done",
};

std::atomic<int> phase{kPhaseBeforeEngine};
Host *fixture = nullptr;
std::string fixed_version;

void require(bool condition, const char *message) {
    if (condition) return;
    fprintf(stderr, "FAIL (%s): %s\n", kPhaseNames[phase.load()], message);
    ExitProcess(1);
}

std::string hostVersion() {
    char buffer[128];
    size_t length = 999;
    require(native_sdk_windows_web_engine_version(fixture, buffer, sizeof(buffer), &length) == 1, "the host answers");
    require(length <= sizeof(buffer), "the answer fits");
    return std::string(buffer, length);
}

/* WebView2's own answer, independent of the host's code path. */
std::string availableVersion() {
    using VersionFn = HRESULT (STDAPICALLTYPE *)(PCWSTR, LPWSTR *);
    HMODULE loader = LoadLibraryW(L"WebView2Loader.dll");
    require(loader != nullptr, "WebView2Loader.dll on PATH");
    auto available = reinterpret_cast<VersionFn>(GetProcAddress(loader, "GetAvailableCoreWebView2BrowserVersionString"));
    require(available != nullptr, "the loader exports GetAvailableCoreWebView2BrowserVersionString");
    LPWSTR version = nullptr;
    const HRESULT hr = available(nullptr, &version);
    std::string text = SUCCEEDED(hr) && version ? narrow(version) : std::string();
    if (version) CoTaskMemFree(version);
    return text;
}

/* WebView2 browser processes this process started. */
int childBrowserProcesses() {
    HANDLE snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    require(snapshot != INVALID_HANDLE_VALUE, "process snapshot");
    PROCESSENTRY32W entry = {};
    entry.dwSize = sizeof(entry);
    int count = 0;
    const DWORD self = GetCurrentProcessId();
    for (BOOL more = Process32FirstW(snapshot, &entry); more; more = Process32NextW(snapshot, &entry)) {
        if (entry.th32ParentProcessID == self && _wcsicmp(entry.szExeFile, L"msedgewebview2.exe") == 0) count += 1;
    }
    CloseHandle(snapshot);
    return count;
}

/* The machine-wide evergreen runtime's version folder, laid out like a
 * fixed-version runtime; empty when the registry does not name one. */
std::wstring installedRuntimeFolder(std::string *version) {
    /* advapi32 is not linked into host harnesses; the host resolves its
     * registry calls the same way. */
    using RegGetValueWFn = LSTATUS(WINAPI *)(HKEY, LPCWSTR, LPCWSTR, DWORD, LPDWORD, PVOID, LPDWORD);
    HMODULE advapi = LoadLibraryW(L"advapi32.dll");
    require(advapi != nullptr, "advapi32");
    auto reg_get_value = reinterpret_cast<RegGetValueWFn>(reinterpret_cast<void *>(GetProcAddress(advapi, "RegGetValueW")));
    require(reg_get_value != nullptr, "RegGetValueW");
    const wchar_t *key = L"SOFTWARE\\WOW6432Node\\Microsoft\\EdgeUpdate\\Clients\\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}";
    wchar_t location[MAX_PATH] = {};
    wchar_t pv[64] = {};
    DWORD location_size = sizeof(location);
    DWORD pv_size = sizeof(pv);
    if (reg_get_value(HKEY_LOCAL_MACHINE, key, L"location", RRF_RT_REG_SZ, nullptr, location, &location_size) != ERROR_SUCCESS) return {};
    if (reg_get_value(HKEY_LOCAL_MACHINE, key, L"pv", RRF_RT_REG_SZ, nullptr, pv, &pv_size) != ERROR_SUCCESS) return {};
    std::wstring folder = std::wstring(location) + L"\\" + pv;
    if (GetFileAttributesW((folder + L"\\msedgewebview2.exe").c_str()) == INVALID_FILE_ATTRIBUTES) return {};
    *version = narrow(pv);
    return folder;
}

void bridge(void *, uint64_t window_id, const char *label, size_t label_len, const char *message, size_t message_len, const char *, size_t) {
    require(window_id == 1 && std::string(label, label_len) == "main", "view identity");
    require(std::string(message, message_len) == "loaded" && phase.load() == kPhaseFirstLoad, "one first document");
    auto found = fixture->webviews.find(webViewKey(1, "main"));
    require(found != fixture->webviews.end() && found->second.environment, "the main view has an environment");
    LPWSTR raw = nullptr;
    require(SUCCEEDED(found->second.environment->get_BrowserVersionString(&raw)) && raw, "the environment's version");
    const std::string running = narrow(raw);
    CoTaskMemFree(raw);
    require(!running.empty(), "a running environment has a version");
    require(hostVersion() == running, "the host answers the environment's version");
    if (!fixed_version.empty()) require(running == fixed_version, "the environment runs the fixed-version folder's runtime");
    require(childBrowserProcesses() > 0, "the WebView started a browser process");

    /* An evergreen update installed while the app runs changes a fresh
     * lookup, not the running environment: the host keeps reporting what
     * runs. Point the lookup at no runtime to stand in for the change. */
    SetEnvironmentVariableW(L"WEBVIEW2_BROWSER_EXECUTABLE_FOLDER", L"C:\\native-sdk-no-webview2-runtime");
    require(availableVersion().empty(), "a fresh lookup now finds nothing");
    require(hostVersion() == running, "the host still answers the running environment's version");

    printf("WebView2 %s\n", running.c_str());
    phase.store(kPhaseDone);
    native_sdk_windows_stop(fixture);
}

void event(void *, const WindowsEvent *incoming) {
    if (incoming->kind == kStart) {
        KillTimer(fixture->windows.find(1)->second.hwnd, kFrameTimerId);
        /* Still no engine: creating the host and its window starts none. */
        require(childBrowserProcesses() == 0, "no browser process before a WebView");
        phase.store(kPhaseFirstLoad);
        const char html[] = "<!doctype html><title>Engine Version Test</title><script>chrome.webview.postMessage('loaded')</script>";
        require(native_sdk_windows_load_window_webview(fixture, 1, html, sizeof(html) - 1, 0, nullptr, 0, nullptr, 0, nullptr, 0, 0) == 1, "load WebView");
    }
}

} // namespace

int main() {
    HANDLE finished = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    require(finished != nullptr, "watchdog event");
    std::thread watchdog([finished] {
        if (WaitForSingleObject(finished, 60000) != WAIT_OBJECT_0) {
            fprintf(stderr, "FAIL: stalled %s\n", kPhaseNames[phase.load()]);
            TerminateProcess(GetCurrentProcess(), 1);
        }
    });
    SetEnvironmentVariableW(L"WEBVIEW2_BROWSER_EXECUTABLE_FOLDER", nullptr);
    const std::string available = availableVersion();
    require(!available.empty(), "a WebView2 runtime is installed");

    fixture = native_sdk_windows_create(
        "webview-engine-version-test", 27, "WebView Engine Version Test", 27,
        "dev.native-sdk.webview-engine-version-test", sizeof("dev.native-sdk.webview-engine-version-test") - 1,
        nullptr, 0, "main", 4, 0, 0, 640, 480,
        0, 0, 0, 1, 0, 0, 0, 2, 0);
    require(fixture != nullptr, "create host");

    require(hostVersion() == available, "before any WebView, the host answers the version a new environment would load");
    require(childBrowserProcesses() == 0, "reading the version starts no browser process");

    SetEnvironmentVariableW(L"WEBVIEW2_BROWSER_EXECUTABLE_FOLDER", L"C:\\native-sdk-no-webview2-runtime");
    require(hostVersion().empty(), "a browser folder without a runtime gives an empty version");
    SetEnvironmentVariableW(L"WEBVIEW2_BROWSER_EXECUTABLE_FOLDER", nullptr);

    const std::wstring folder = installedRuntimeFolder(&fixed_version);
    if (folder.empty()) {
        puts("note: no machine-wide WebView2 runtime folder in the registry; the fixed-version folder check is skipped");
    } else {
        SetEnvironmentVariableW(L"WEBVIEW2_BROWSER_EXECUTABLE_FOLDER", folder.c_str());
        require(hostVersion() == fixed_version, "a fixed-version folder gives that runtime's version");
    }
    require(childBrowserProcesses() == 0, "reading the version starts no browser process");

    const char origins[] = "zero://inline";
    native_sdk_windows_set_security_policy(fixture, origins, sizeof(origins) - 1, nullptr, 0, 0);
    native_sdk_windows_set_bridge_callback(fixture, bridge, nullptr);
    native_sdk_windows_run(fixture, event, nullptr);
    require(phase.load() == kPhaseDone, "the loop finished every phase");
    native_sdk_windows_destroy(fixture);
    SetEvent(finished);
    watchdog.join();
    CloseHandle(finished);
    puts("PASS: Windows WebView engine version");
    return 0;
}
