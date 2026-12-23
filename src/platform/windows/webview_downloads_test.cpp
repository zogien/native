/* Page downloads and permission requests in the Windows host, against a
 * real (hidden) WebView. The production host is compiled in, and the
 * page's downloads go to a temporary folder set as the profile's download
 * folder:
 *
 *  1. "downloads_folder": a page's <a download> of a blob is saved there
 *     without asking, reported as started then completed with its path;
 *     a second download of the same name is saved as "name (1).ext".
 *  2. "deny": the download is cancelled and reported once, with no path,
 *     and no file is written.
 *  3. "ask": the save dialog's answer decides. The dialog itself is
 *     replaced (g_download_save_dialog), since this test cannot click one:
 *     it gets the window as owner, the download folder and the suggested
 *     name; a chosen file is where the download goes, and no choice
 *     cancels it. Then the real dialog: it opens on a thread of its own,
 *     owned by the download's window, and closing it cancels the download.
 *     A view going away while its dialog is open cancels the download at
 *     once, and the dialog's late answer reports nothing more.
 *  4. Permissions: a notification request the manifest denies is denied,
 *     and once the manifest allows notifications, the next request is
 *     granted: neither asks, and the denial was not kept in the profile.
 *     States the profile saved earlier are cleared for the kinds the
 *     manifest answers, and kept for the kinds it leaves to the user.
 *
 * Downloads and requests start from a click sent through DevTools Protocol
 * input, as a user's would: Chromium drops a second script-started
 * download without one. WebView2's own prompts ("ask" permissions) need a
 * user, so they are not exercised. A watchdog names the phase that
 * stalled. */
#include "webview2_host.cpp"

#include <functional>

namespace {

template <> struct WebView2HandlerIid<ICoreWebView2ExecuteScriptCompletedHandler> {
    static const GUID &value() { return IID_ICoreWebView2ExecuteScriptCompletedHandler; }
};
template <> struct WebView2HandlerIid<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler> {
    static const GUID &value() { return IID_ICoreWebView2CallDevToolsProtocolMethodCompletedHandler; }
};

enum Phase {
    kPhaseFirstLoad,
    kPhaseFolderFirst,
    kPhaseFolderSecond,
    kPhaseDeny,
    kPhaseAskChosen,
    kPhaseAskCancelled,
    kPhaseAskRealDialog,
    kPhaseViewClosing,
    kPhaseNotificationsDenied,
    kPhaseNotificationsAllowed,
    kPhaseSavedStates,
    kPhaseDone,
};
const char *const kPhaseNames[] = {
    "waiting for the first document",
    "saving to the download folder",
    "saving the same name again",
    "denying a download",
    "asking, with a file chosen",
    "asking, with the dialog cancelled",
    "asking with the real dialog",
    "closing the view while its dialog is open",
    "requesting denied notifications",
    "requesting allowed notifications",
    "clearing saved permission states",
    "done",
};

std::atomic<int> phase{kPhaseFirstLoad};
Host *fixture = nullptr;
std::wstring folder;
std::string folder_utf8;
/* Notification requests the page raised, seen after the host answered. */
int permission_requests = 0;

void require(bool condition, const char *message) {
    if (condition) return;
    fprintf(stderr, "FAIL (%s): %s\n", kPhaseNames[phase.load()], message);
    ExitProcess(1);
}

ChildWebView &mainView() {
    auto found = fixture->webviews.find(webViewKey(1, "main"));
    require(found != fixture->webviews.end(), "main view exists");
    return found->second;
}

/* Set what the page's full-window button does, then click it through
 * DevTools Protocol input: a user's click, so Chromium lets every download
 * and permission request through as it would for one. */
void runScript(const wchar_t *script) {
    ICoreWebView2 *webview = mainView().webview.Get();
    const std::wstring action = std::wstring(L"window.action=function(){") + script + L"}";
    require(SUCCEEDED(webview->ExecuteScript(action.c_str(), Callback<ICoreWebView2ExecuteScriptCompletedHandler>(
        [webview](HRESULT, LPCWSTR) -> HRESULT {
            for (const wchar_t *type : {L"mousePressed", L"mouseReleased"}) {
                wchar_t params[160];
                swprintf(params, 160, L"{\"type\":\"%ls\",\"x\":50,\"y\":50,\"button\":\"left\",\"buttons\":1,\"clickCount\":1}", type);
                webview->CallDevToolsProtocolMethod(L"Input.dispatchMouseEvent", params,
                    Callback<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler>([](HRESULT, LPCWSTR) -> HRESULT { return S_OK; }).Get());
            }
            return S_OK;
        }).Get())), "run a page script");
}

std::string readFile(const std::string &path) {
    FILE *file = fopen(path.c_str(), "rb");
    if (!file) return std::string("<missing>");
    std::string bytes;
    char buffer[256];
    size_t count = 0;
    while ((count = fread(buffer, 1, sizeof(buffer), file)) > 0) bytes.append(buffer, count);
    fclose(file);
    return bytes;
}

bool exists(const std::string &path) {
    return GetFileAttributesW(widen(path).c_str()) != INVALID_FILE_ATTRIBUTES;
}

void policies(int downloads, int notifications) {
    native_sdk_windows_set_webview_policies(fixture, downloads, kWebViewPermissionAsk, kWebViewPermissionAsk, kWebViewPermissionAsk, notifications, kWebViewPermissionAsk);
}

/* The replaced save dialogs: one chooses chosen.csv in the folder, after
 * checking what the dialog would have shown; the other is cancelled. */
void chooseFile(DownloadPrompt &prompt) {
    if (prompt.owner != fixture->windows.find(1)->second.hwnd || prompt.folder != folder || prompt.name != L"asked.csv") {
        fprintf(stderr, "dialog: owner %p folder %s name %s\n", static_cast<void *>(prompt.owner), narrow(prompt.folder).c_str(), narrow(prompt.name).c_str());
        prompt.chosen.clear();
        return;
    }
    prompt.chosen = folder + L"\\chosen.csv";
}

void cancelSaveDialog(DownloadPrompt &prompt) {
    prompt.chosen.clear();
}

/* A dialog still open when its view goes away: it answers only once the
 * host has cancelled it, and then with a file, which must change nothing. */
void answerAfterCancel(DownloadPrompt &prompt) {
    for (int waited = 0; waited < 500; ++waited) {
        {
            std::lock_guard<std::mutex> lock(fixture->download_prompt_queue->mutex);
            if (prompt.cancel_requested) break;
        }
        Sleep(20);
    }
    prompt.chosen = folder + L"\\late.csv";
}

VOID CALLBACK closeView(HWND, UINT, UINT_PTR timer, DWORD) {
    if (fixture->pending_downloads.size() != 1) return;
    KillTimer(nullptr, timer);
    endViewDownloads(fixture, 1, "main", kWebViewDownloadCancelled);
    require(fixture->pending_downloads.empty(), "the view's waiting download ended with it");
}

/* SetPermissionState's completion, running the next step. */
class StateSet final : public ICoreWebView2SetPermissionStateCompletedHandler {
public:
    explicit StateSet(std::function<void(HRESULT)> next) : next_(std::move(next)) {}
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
    HRESULT STDMETHODCALLTYPE Invoke(HRESULT result) override {
        next_(result);
        return S_OK;
    }

private:
    std::atomic<ULONG> refs_{1};
    std::function<void(HRESULT)> next_;
};

ComPtr<ICoreWebView2Profile4> permissionProfile() {
    ComPtr<ICoreWebView2_13> webview;
    require(SUCCEEDED(mainView().webview->QueryInterface(IID_ICoreWebView2_13, reinterpret_cast<void **>(webview.GetAddressOf()))) && webview, "ICoreWebView2_13");
    ComPtr<ICoreWebView2Profile> profile;
    require(SUCCEEDED(webview->get_Profile(&profile)) && profile, "profile");
    ComPtr<ICoreWebView2Profile4> permissions;
    require(SUCCEEDED(profile->QueryInterface(IID_ICoreWebView2Profile4, reinterpret_cast<void **>(permissions.GetAddressOf()))) && permissions, "ICoreWebView2Profile4");
    return permissions;
}

void setSavedState(COREWEBVIEW2_PERMISSION_KIND kind, COREWEBVIEW2_PERMISSION_STATE state, std::function<void(HRESULT)> next) {
    ComPtr<ICoreWebView2SetPermissionStateCompletedHandler> done;
    done.Attach(new StateSet(std::move(next)));
    require(SUCCEEDED(permissionProfile()->SetPermissionState(kind, L"https://example.com", state, done.Get())), "save a permission state");
}

VOID CALLBACK pollSavedStates(HWND, UINT, UINT_PTR timer, DWORD);

/* Two saved states for one site, then the reset the first WebView runs,
 * with only a child denying notifications and all views asking for geolocation. */
void startSavedStates() {
    phase.store(kPhaseSavedStates);
    setSavedState(COREWEBVIEW2_PERMISSION_KIND_NOTIFICATIONS, COREWEBVIEW2_PERMISSION_STATE_ALLOW, [](HRESULT saved) {
        require(SUCCEEDED(saved), "a saved notification state");
        setSavedState(COREWEBVIEW2_PERMISSION_KIND_GEOLOCATION, COREWEBVIEW2_PERMISSION_STATE_ALLOW, [](HRESULT saved_too) {
            require(SUCCEEDED(saved_too), "a saved geolocation state");
            policies(kWebViewDownloadsAsk, kWebViewPermissionAsk);
            static const char *origins[] = { "*" };
            static const native_sdk_webview_policy_t child = { "browser", origins, 1, {0, 0, 0, kWebViewPermissionDeny, 0} };
            native_sdk_windows_set_webview_security(fixture, &child, 1);
            fixture->permission_states_reset = false;
            resetSavedPermissionStates(fixture, mainView().webview.Get());
            require(SetTimer(nullptr, 0, 100, pollSavedStates) != 0, "saved state poll timer");
        });
    });
}

int saved_state_polls = 0;

VOID CALLBACK pollSavedStates(HWND, UINT, UINT_PTR timer, DWORD) {
    KillTimer(nullptr, timer);
    saved_state_polls += 1;
    require(saved_state_polls < 50, "the saved notification state is cleared");
    require(SUCCEEDED(permissionProfile()->GetNonDefaultPermissionSettings(Callback<ICoreWebView2GetNonDefaultPermissionSettingsCompletedHandler>(
        [](HRESULT result, ICoreWebView2PermissionSettingCollectionView *settings) -> HRESULT {
            require(SUCCEEDED(result) && settings, "saved permission states");
            bool notification = false, geolocation = false;
            UINT32 count = 0;
            settings->get_Count(&count);
            for (UINT32 index = 0; index < count; ++index) {
                ComPtr<ICoreWebView2PermissionSetting> setting;
                if (FAILED(settings->GetValueAtIndex(index, &setting)) || !setting) continue;
                COREWEBVIEW2_PERMISSION_KIND kind = COREWEBVIEW2_PERMISSION_KIND_UNKNOWN_PERMISSION;
                setting->get_PermissionKind(&kind);
                LPWSTR origin = nullptr;
                setting->get_PermissionOrigin(&origin);
                const bool site = origin && wcsstr(origin, L"example.com") != nullptr;
                if (origin) CoTaskMemFree(origin);
                if (!site) continue;
                if (kind == COREWEBVIEW2_PERMISSION_KIND_NOTIFICATIONS) notification = true;
                if (kind == COREWEBVIEW2_PERMISSION_KIND_GEOLOCATION) geolocation = true;
            }
            if (notification) {
                require(SetTimer(nullptr, 0, 100, pollSavedStates) != 0, "saved state poll timer");
                return S_OK;
            }
            require(geolocation, "a state the manifest leaves to the user stays");
            setSavedState(COREWEBVIEW2_PERMISSION_KIND_GEOLOCATION, COREWEBVIEW2_PERMISSION_STATE_DEFAULT, [](HRESULT) {
                phase.store(kPhaseDone);
                native_sdk_windows_stop(fixture);
            });
            return S_OK;
        }).Get())), "read saved permission states");
}

/* The download steps the phase is waiting for. */
struct Step {
    int state;
    std::string path;
};
std::vector<Step> expected;
size_t next_step = 0;
uint64_t current_id = 0;

VOID CALLBACK closeRealDialog(HWND, UINT, UINT_PTR timer, DWORD);

void expectDownload(Phase next, const wchar_t *script, std::vector<Step> steps) {
    phase.store(next);
    expected = std::move(steps);
    next_step = 0;
    current_id = 0;
    runScript(script);
}

void startPhase(Phase next) {
    switch (next) {
        case kPhaseFolderFirst:
            policies(kWebViewDownloadsFolder, kWebViewPermissionAsk);
            expectDownload(next, L"save('report.csv')", {{kWebViewDownloadStarted, folder_utf8 + "\\report.csv"}, {kWebViewDownloadCompleted, folder_utf8 + "\\report.csv"}});
            break;
        case kPhaseFolderSecond:
            expectDownload(next, L"save('report.csv')", {{kWebViewDownloadStarted, folder_utf8 + "\\report (1).csv"}, {kWebViewDownloadCompleted, folder_utf8 + "\\report (1).csv"}});
            break;
        case kPhaseDeny:
            policies(kWebViewDownloadsDeny, kWebViewPermissionAsk);
            expectDownload(next, L"save('denied.csv')", {{kWebViewDownloadCancelled, ""}});
            break;
        case kPhaseAskChosen:
            policies(kWebViewDownloadsAsk, kWebViewPermissionAsk);
            g_download_save_dialog = chooseFile;
            expectDownload(next, L"save('asked.csv')", {{kWebViewDownloadStarted, folder_utf8 + "\\chosen.csv"}, {kWebViewDownloadCompleted, folder_utf8 + "\\chosen.csv"}});
            break;
        case kPhaseAskCancelled:
            g_download_save_dialog = cancelSaveDialog;
            expectDownload(next, L"save('cancelled.csv')", {{kWebViewDownloadCancelled, ""}});
            break;
        case kPhaseAskRealDialog:
            g_download_save_dialog = showDownloadSaveDialog;
            expectDownload(next, L"save('closed.csv')", {{kWebViewDownloadCancelled, ""}});
            require(SetTimer(nullptr, 0, 100, closeRealDialog) != 0, "dialog poll timer");
            break;
        case kPhaseViewClosing:
            g_download_save_dialog = answerAfterCancel;
            expectDownload(next, L"save('viewclosed.csv')", {{kWebViewDownloadCancelled, ""}});
            require(SetTimer(nullptr, 0, 100, closeView) != 0, "view close timer");
            break;
        case kPhaseNotificationsDenied:
            phase.store(next);
            policies(kWebViewDownloadsAsk, kWebViewPermissionDeny);
            runScript(L"notify()");
            break;
        case kPhaseNotificationsAllowed:
            phase.store(next);
            policies(kWebViewDownloadsAsk, kWebViewPermissionAllow);
            runScript(L"notify()");
            break;
        default:
            break;
    }
}

VOID CALLBACK nextPhase(HWND, UINT, UINT_PTR timer, DWORD) {
    KillTimer(nullptr, timer);
    switch (phase.load()) {
        case kPhaseFolderFirst:
            require(readFile(folder_utf8 + "\\report.csv") == "a,b\n1,2\n", "the saved file has the page's bytes");
            startPhase(kPhaseFolderSecond);
            break;
        case kPhaseFolderSecond:
            require(readFile(folder_utf8 + "\\report (1).csv") == "a,b\n1,2\n", "the second file is numbered");
            startPhase(kPhaseDeny);
            break;
        case kPhaseDeny:
            require(!exists(folder_utf8 + "\\denied.csv"), "a denied download writes nothing");
            startPhase(kPhaseAskChosen);
            break;
        case kPhaseAskChosen:
            require(readFile(folder_utf8 + "\\chosen.csv") == "a,b\n1,2\n", "the download goes to the chosen file");
            require(!exists(folder_utf8 + "\\asked.csv"), "and not to the suggested one");
            startPhase(kPhaseAskCancelled);
            break;
        case kPhaseAskCancelled:
            require(!exists(folder_utf8 + "\\cancelled.csv"), "a cancelled dialog writes nothing");
            require(fixture->pending_downloads.empty() && fixture->active_downloads.empty(), "no download is left");
            startPhase(kPhaseAskRealDialog);
            break;
        case kPhaseAskRealDialog:
            require(!exists(folder_utf8 + "\\closed.csv"), "a closed dialog writes nothing");
            require(fixture->pending_downloads.empty() && fixture->active_downloads.empty(), "no download is left");
            startPhase(kPhaseViewClosing);
            break;
        case kPhaseViewClosing:
            /* The dialog's thread answers after the cancel; give its late
             * answer time to arrive, which must report nothing. */
            Sleep(300);
            finishDownloadPrompts(fixture);
            require(!exists(folder_utf8 + "\\late.csv") && !exists(folder_utf8 + "\\viewclosed.csv"), "a view's cancelled download writes nothing");
            require(fixture->pending_downloads.empty() && fixture->active_downloads.empty(), "no download is left");
            startPhase(kPhaseNotificationsDenied);
            break;
        default:
            break;
    }
}

/* The real save dialog: once its thread shows it, check it is the
 * download's window's, then close it as the title bar's close would. */
BOOL CALLBACK findSaveDialog(HWND hwnd, LPARAM found) {
    wchar_t class_name[8] = {};
    if (GetClassNameW(hwnd, class_name, 8) > 0 && wcscmp(class_name, L"#32770") == 0 && IsWindowVisible(hwnd)) {
        *reinterpret_cast<HWND *>(found) = hwnd;
        return FALSE;
    }
    return TRUE;
}

VOID CALLBACK closeRealDialog(HWND, UINT, UINT_PTR timer, DWORD) {
    if (fixture->pending_downloads.size() != 1) return;
    const DownloadPrompt &prompt = *fixture->pending_downloads.begin()->second.prompt;
    DWORD thread_id = 0;
    {
        std::lock_guard<std::mutex> lock(fixture->download_prompt_queue->mutex);
        thread_id = prompt.thread_id;
    }
    HWND dialog = nullptr;
    if (thread_id == 0) return;
    EnumThreadWindows(thread_id, findSaveDialog, reinterpret_cast<LPARAM>(&dialog));
    if (!dialog) return;
    KillTimer(nullptr, timer);
    require(GetWindow(dialog, GW_OWNER) == fixture->windows.find(1)->second.hwnd, "the dialog belongs to the download's window");
    require(prompt.name == L"closed.csv", "the dialog suggests the page's name");
    PostMessageW(dialog, WM_CLOSE, 0, 0);
}

void downloaded(const WindowsEvent *incoming) {
    require(incoming->window_id == 1 && std::string(incoming->view_label, incoming->view_label_len) == "main", "the download names its view");
    require(next_step < expected.size(), "no step after the download ended");
    const Step &step = expected[next_step];
    const std::string path(incoming->download_path, incoming->download_path_len);
    const std::string url(incoming->download_url, incoming->download_url_len);
    if (incoming->download_state != step.state || path != step.path) {
        fprintf(stderr, "step %zu: state %d path %s, expected state %d path %s\n", next_step, incoming->download_state, path.c_str(), step.state, step.path.c_str());
        require(false, "the expected download step");
    }
    require(url.compare(0, 5, "blob:") == 0, "the download's URL is the page's blob");
    if (next_step == 0) {
        current_id = incoming->download_id;
        require(current_id != 0, "a download id");
    } else {
        require(incoming->download_id == current_id, "every step has the download's id");
    }
    next_step += 1;
    if (next_step == expected.size()) require(SetTimer(nullptr, 0, 50, nextPhase) != 0, "next phase timer");
}

void bridge(void *, uint64_t window_id, const char *label, size_t label_len, const char *message_bytes, size_t message_len, const char *, size_t) {
    require(window_id == 1 && std::string(label, label_len) == "main", "view identity");
    const std::string message(message_bytes, message_len);
    if (message == "loaded") {
        require(phase.load() == kPhaseFirstLoad, "one first document");
        /* The profile's download folder is where WebView2 suggests saving;
         * point it at the test folder before any download. */
        ComPtr<ICoreWebView2_13> webview;
        require(SUCCEEDED(mainView().webview->QueryInterface(IID_ICoreWebView2_13, reinterpret_cast<void **>(webview.GetAddressOf()))) && webview, "ICoreWebView2_13");
        ComPtr<ICoreWebView2Profile> profile;
        require(SUCCEEDED(webview->get_Profile(&profile)) && profile, "profile");
        require(SUCCEEDED(profile->put_DefaultDownloadFolderPath(folder.c_str())), "download folder");
        /* Every download here is script-started; let more than one through
         * without WebView2's prompt. */
        EventRegistrationToken token = {};
        require(SUCCEEDED(mainView().webview->add_PermissionRequested(Callback<ICoreWebView2PermissionRequestedEventHandler>(
            [](ICoreWebView2 *, ICoreWebView2PermissionRequestedEventArgs *args) -> HRESULT {
                COREWEBVIEW2_PERMISSION_KIND kind = COREWEBVIEW2_PERMISSION_KIND_UNKNOWN_PERMISSION;
                args->get_PermissionKind(&kind);
                COREWEBVIEW2_PERMISSION_STATE state = COREWEBVIEW2_PERMISSION_STATE_DEFAULT;
                args->get_State(&state);
                if (kind == COREWEBVIEW2_PERMISSION_KIND_NOTIFICATIONS) {
                    const int expected_state = phase.load() == kPhaseNotificationsDenied ? COREWEBVIEW2_PERMISSION_STATE_DENY : COREWEBVIEW2_PERMISSION_STATE_ALLOW;
                    require(state == expected_state, "the host answered the request from the manifest");
                    permission_requests += 1;
                }
                if (kind == COREWEBVIEW2_PERMISSION_KIND_MULTIPLE_AUTOMATIC_DOWNLOADS) args->put_State(COREWEBVIEW2_PERMISSION_STATE_ALLOW);
                return S_OK;
            }).Get(), &token)), "allow repeated downloads");
        startPhase(kPhaseFolderFirst);
        return;
    }
    if (phase.load() == kPhaseNotificationsDenied) {
        if (message != "notify:denied") fprintf(stderr, "notifications: %s\n", message.c_str());
        require(message == "notify:denied", "a denied notification request is denied");
        require(permission_requests == 1, "the denial was the host's answer to one request");
        startPhase(kPhaseNotificationsAllowed);
        return;
    }
    if (phase.load() == kPhaseNotificationsAllowed) {
        if (message != "notify:granted") fprintf(stderr, "notifications: %s\n", message.c_str());
        require(message == "notify:granted", "an allowed notification request is granted");
        require(permission_requests == 2, "the earlier denial was not kept: the request was asked again");
        startSavedStates();
        return;
    }
    fprintf(stderr, "message: %s\n", message.c_str());
    require(false, "an expected page message");
}

void event(void *, const WindowsEvent *incoming) {
    if (incoming->kind == kStart) {
        KillTimer(fixture->windows.find(1)->second.hwnd, kFrameTimerId);
        const char html[] =
            "<!doctype html><title>Downloads Test</title><body style=\"margin:0\">"
            "<button style=\"position:fixed;left:0;top:0;width:100%;height:100%\" onclick=\"window.action&&window.action()\">act</button><script>"
            "function save(name){var a=document.createElement('a');a.href=URL.createObjectURL(new Blob(['a,b\\n1,2\\n'],{type:'text/csv'}));a.download=name;document.body.appendChild(a);a.click();a.remove();}"
            "function notify(){Notification.requestPermission().then(function(r){chrome.webview.postMessage('notify:'+r)})}"
            "chrome.webview.postMessage('loaded')"
            "</script>";
        require(native_sdk_windows_load_window_webview(fixture, 1, html, sizeof(html) - 1, 0, nullptr, 0, nullptr, 0, nullptr, 0, 0) == 1, "load WebView");
        return;
    }
    if (incoming->kind == kWebViewDownload) downloaded(incoming);
}

void removeFolder() {
    WIN32_FIND_DATAW found = {};
    HANDLE search = FindFirstFileW((folder + L"\\*").c_str(), &found);
    if (search != INVALID_HANDLE_VALUE) {
        do {
            if ((found.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0) DeleteFileW((folder + L"\\" + found.cFileName).c_str());
        } while (FindNextFileW(search, &found));
        FindClose(search);
    }
    RemoveDirectoryW(folder.c_str());
}

} // namespace

int main() {
    require(downloadReportUrl(L"data:text/csv;base64,YSxi") == "data:text/csv;base64", "a data: URL loses its payload");
    require(downloadReportUrl(L"https://example.com/a.zip?x=1") == "https://example.com/a.zip?x=1", "other URLs stay whole");

    wchar_t temp[MAX_PATH] = {};
    require(GetTempPathW(MAX_PATH, temp) > 0, "temp path");
    folder = std::wstring(temp) + L"native-sdk-downloads-test-" + std::to_wstring(GetCurrentProcessId());
    if (!folder.empty() && (folder.back() == L'\\')) folder.pop_back();
    require(CreateDirectoryW(folder.c_str(), nullptr) != 0, "test folder");
    folder_utf8 = narrow(folder);
    const std::wstring taken = folder + L"\\taken.txt";
    FILE *file = _wfopen(taken.c_str(), L"wb");
    require(file != nullptr, "a taken name");
    fclose(file);
    require(uniqueDownloadPath(taken) == folder + L"\\taken (1).txt", "a taken name is numbered");
    require(uniqueDownloadPath(folder + L"\\free.txt") == folder + L"\\free.txt", "a free name stays");
    DeleteFileW(taken.c_str());

    HANDLE finished = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    require(finished != nullptr, "watchdog event");
    std::thread watchdog([finished] {
        if (WaitForSingleObject(finished, 60000) != WAIT_OBJECT_0) {
            fprintf(stderr, "FAIL: stalled %s\n", kPhaseNames[phase.load()]);
            TerminateProcess(GetCurrentProcess(), 1);
        }
    });
    fixture = native_sdk_windows_create(
        "webview-downloads-test", 22, "WebView Downloads Test", 22,
        "dev.native-sdk.webview-downloads-test", sizeof("dev.native-sdk.webview-downloads-test") - 1,
        nullptr, 0, "main", 4, 0, 0, 640, 480,
        0, 0, 0, 1, 0, 0, 0, 2, 0);
    require(fixture != nullptr, "create host");
    const char origins[] = "zero://inline";
    native_sdk_windows_set_security_policy(fixture, origins, sizeof(origins) - 1, nullptr, 0, 0);
    const char *origins_for_child[] = { "*" };
    const native_sdk_webview_policy_t child = { "browser", origins_for_child, 1, {0, 2, 0, 0, 0} };
    native_sdk_windows_set_webview_security(fixture, &child, 1);
    native_sdk_windows_set_webview_policies(fixture, 0, kWebViewPermissionAllow, 0, 0, 0, 0);
    require(webViewPermissionPolicy(fixture, "main", COREWEBVIEW2_PERMISSION_KIND_CAMERA) == kWebViewPermissionAllow, "main camera allowed");
    require(webViewPermissionPolicy(fixture, "browser", COREWEBVIEW2_PERMISSION_KIND_CAMERA) == kWebViewPermissionAsk, "child camera asks");
    require(webViewPermissionPolicy(fixture, "browser", COREWEBVIEW2_PERMISSION_KIND_MICROPHONE) == kWebViewPermissionDeny, "child microphone denied");
    require(resetPermissionKind(fixture, COREWEBVIEW2_PERMISSION_KIND_CAMERA) && resetPermissionKind(fixture, COREWEBVIEW2_PERMISSION_KIND_MICROPHONE), "both sets of answers clear stored grants");
    require(!childAllowsUrl(&child, virtualAssetEntryUrl("index.html")), "web wildcard excludes packaged pages");
    ChildWebView packaged;
    packaged.asset_origin = "zero://docs";
    const char *docs_origins[] = { "zero://docs" };
    const native_sdk_webview_policy_t docs = { "docs", docs_origins, 1, {} };
    require(childAllowsUrl(&docs, virtualAssetEntryUrl("index.html"), &packaged), "match a packaged page by its logical origin");
    require(childAllowsUrl(&child, "https://other.example/file") && !childAllowsUrl(&child, "file:///secret"), "child download URL");
    policies(kWebViewDownloadsAsk, kWebViewPermissionAsk);
    native_sdk_windows_set_webview_security(fixture, nullptr, 0);
    native_sdk_windows_set_bridge_callback(fixture, bridge, nullptr);
    native_sdk_windows_run(fixture, event, nullptr);
    require(phase.load() == kPhaseDone, "the loop finished every phase");
    native_sdk_windows_destroy(fixture);
    removeFolder();
    SetEvent(finished);
    watchdog.join();
    CloseHandle(finished);
    puts("PASS: Windows WebView downloads and permissions");
    return 0;
}
