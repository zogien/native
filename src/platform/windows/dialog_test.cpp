/* Asynchronous dialogs against the production Windows host. Each phase
 * opens real dialogs on their own threads and drives them with window
 * messages only, no input injection:
 *
 *  activation  With the app in the foreground, its own dialog (on a thread
 *              of its own) does not deactivate the app, and another
 *              process taking the foreground from that dialog does. It
 *              runs first, while a just-started process may still take the
 *              foreground; it is skipped where it cannot. The app window
 *              is hidden again afterwards.
 *  owned       An open dialog owned by the app window: the request returns
 *              at once, the owner is disabled while it shows, app timers
 *              keep firing, and a cancel reports cancelled on a wake with
 *              the owner enabled again.
 *  early       Dialogs cancelled in the turn that requested them, before
 *              their windows exist, report cancelled.
 *  button      A task dialog's second button reports selected/secondary.
 *  save        Accepting a save dialog reports the chosen path.
 *  close       Destroying a dialog's window cancels the dialog.
 *  parentless  A dialog without a window leaves the app window enabled.
 *  teardown    Destroying the host with a dialog open returns at once, and
 *              the dialog closes on its own thread.
 *
 * Every dialog reports exactly once. A watchdog names the phase that
 * stalled. */
#include "webview2_host.cpp"

namespace {

enum Phase { kPhaseActivation, kPhaseOwned, kPhaseEarly, kPhaseButton, kPhaseSave, kPhaseClose, kPhaseParentless, kPhaseTeardown, kPhaseDone };
const char *const kPhaseNames[] = {
    "activation: the app's own dialog keeps the app active, another process deactivates it",
    "owned: an owned open dialog shows, timers fire, and its cancel reports",
    "early: dialogs cancelled before they show report cancelled",
    "button: a task dialog button reports its answer",
    "save: an accepted save dialog reports its path",
    "close: a closing window cancels its dialog",
    "parentless: a dialog without a window leaves the app window enabled",
    "teardown: the host goes away with a dialog open",
    "done",
};
constexpr const char *kHoldForegroundArg = "--hold-foreground";
constexpr uint64_t kAppTimerId = 91;

std::atomic<int> phase{kPhaseActivation};
Host *fixture = nullptr;
int timer_ticks = 0;
int ticks_when_shown = -1;
bool cancel_sent = false;
std::map<uint64_t, WindowsDialogResult> results;
std::map<uint64_t, std::string> result_paths;
std::string save_name;
DWORD teardown_thread = 0;
int deactivated_events = 0;

/* The activation phase's progress. */
enum ActivationStep { kTakeForeground, kAwaitForeground, kAwaitDialog, kAwaitOtherProcess, kAwaitDeactivation, kAwaitCancel };
ActivationStep activation_step = kTakeForeground;
ULONGLONG activation_deadline = 0;
int deactivated_before_switch = 0;
int dialog_foreground_ticks = -1;
PROCESS_INFORMATION other_process = {};

void require(bool condition, const char *message) {
    if (condition) return;
    fprintf(stderr, "FAIL (%s): %s\n", kPhaseNames[phase.load()], message);
    ExitProcess(1);
}

HWND appWindow(uint64_t window_id) {
    auto found = fixture->windows.find(window_id);
    return found == fixture->windows.end() ? nullptr : found->second.hwnd;
}

DWORD dialogThread(uint64_t id) {
    std::lock_guard<std::mutex> lock(fixture->dialog_queue->mutex);
    auto found = fixture->dialogs.find(id);
    return found == fixture->dialogs.end() ? 0 : found->second->thread_id;
}

BOOL CALLBACK findVisibleDialog(HWND hwnd, LPARAM lparam) {
    wchar_t class_name[8] = {};
    if (!IsWindowVisible(hwnd) || GetClassNameW(hwnd, class_name, 8) == 0 || wcscmp(class_name, L"#32770") != 0) return TRUE;
    *reinterpret_cast<HWND *>(lparam) = hwnd;
    return FALSE;
}

BOOL CALLBACK findAnyDialog(HWND hwnd, LPARAM lparam) {
    wchar_t class_name[8] = {};
    if (GetClassNameW(hwnd, class_name, 8) == 0 || wcscmp(class_name, L"#32770") != 0) return TRUE;
    *reinterpret_cast<HWND *>(lparam) = hwnd;
    return FALSE;
}

/* The dialog's window once it is on screen, else null. */
HWND shownDialog(uint64_t id) {
    const DWORD thread_id = dialogThread(id);
    if (thread_id == 0) return nullptr;
    HWND found = nullptr;
    EnumThreadWindows(thread_id, findVisibleDialog, reinterpret_cast<LPARAM>(&found));
    return found;
}

void requestOpen(uint64_t id, uint64_t parent_window_id) {
    WindowsOpenDialogOpts open = {};
    open.title = "Dialog Test";
    open.title_len = strlen(open.title);
    WindowsDialogRequest request = {};
    request.id = id;
    request.parent_window_id = parent_window_id;
    request.kind = kDialogOpen;
    request.open_opts = &open;
    require(native_sdk_windows_request_dialog(fixture, &request) == 1, "open dialog requested");
}

void checkDismissalButtons() {
    struct Case {
        bool secondary, tertiary;
        int cancel_role, sync_task, message_box_cancel, message_box_no;
    };
    const Case cases[] = {
        {false, false, 0, 0, 1, 0}, // MB_OK returns IDOK on Escape
        {true, false, 0, 1, 1, 0},
        {false, true, 0, 2, 1, 0}, // preserve the legacy MessageBoxW mapping
        {true, true, 0, 1, 2, 1},
        {true, false, 1, 1, 1, 0},
        {false, true, 2, 2, 2, 0},
        {true, true, 1, 1, 1, 2},
        {true, true, 2, 2, 2, 1},
    };
    for (const auto &c : cases) {
        DialogRequest spec;
        if (c.secondary) spec.secondary_button = "Second";
        if (c.tertiary) spec.tertiary_button = "Third";
        spec.cancel_role = c.cancel_role;
        require(taskDialogButton(spec, IDCANCEL, true) == c.sync_task, "synchronous task dialog dismissal");
        require(taskDialogButton(spec, IDCANCEL, false) == (c.cancel_role ? c.cancel_role : -1), "asynchronous task dialog dismissal");
        require(messageBoxButton(spec, IDCANCEL) == c.message_box_cancel, "message box Cancel");
        require(messageBoxButton(spec, IDNO) == c.message_box_no, "message box No");
        require(messageBoxButton(spec, IDOK) == 0 && messageBoxButton(spec, IDYES) == 0, "message box default button");
    }
}

void requestMessage(uint64_t id, uint64_t parent_window_id) {
    WindowsMessageDialogOpts message = {};
    message.title = "Dialog Test";
    message.title_len = strlen(message.title);
    message.message = "Pick the second button";
    message.message_len = strlen(message.message);
    message.cancel_role = NATIVE_SDK_DIALOG_TERTIARY;
    message.primary_button = "First";
    message.primary_button_len = strlen(message.primary_button);
    message.secondary_button = "Second";
    message.secondary_button_len = strlen(message.secondary_button);
    message.tertiary_button = "Third";
    message.tertiary_button_len = strlen(message.tertiary_button);
    WindowsDialogRequest request = {};
    request.id = id;
    request.parent_window_id = parent_window_id;
    request.kind = kDialogMessage;
    request.message_opts = &message;
    require(native_sdk_windows_request_dialog(fixture, &request) == 1, "message dialog requested");
}

void requestSave(uint64_t id) {
    wchar_t temp[MAX_PATH] = {};
    require(GetTempPathW(MAX_PATH, temp) > 0, "temp directory");
    std::string folder = narrow(std::wstring(temp));
    save_name = "native-sdk-dialog-test-" + std::to_string(GetCurrentProcessId()) + ".txt";
    WindowsSaveDialogOpts save = {};
    save.title = "Dialog Test";
    save.title_len = strlen(save.title);
    save.default_path = folder.data();
    save.default_path_len = folder.size();
    save.default_name = save_name.data();
    save.default_name_len = save_name.size();
    WindowsDialogRequest request = {};
    request.id = id;
    request.parent_window_id = 1;
    request.kind = kDialogSave;
    request.save_opts = &save;
    require(native_sdk_windows_request_dialog(fixture, &request) == 1, "save dialog requested");
}

bool finished(uint64_t id) { return results.count(id) != 0; }
void requireResult(uint64_t id, int outcome, const char *message);

DWORD foregroundProcess() {
    DWORD process_id = 0;
    HWND foreground = GetForegroundWindow();
    if (foreground) GetWindowThreadProcessId(foreground, &process_id);
    return process_id;
}

/* This test again, as another process that takes the foreground for a
 * while (holdForeground). The foreground process may hand it over. */
void startOtherProcess() {
    wchar_t path[MAX_PATH] = {};
    require(GetModuleFileNameW(nullptr, path, MAX_PATH) > 0, "own path");
    std::wstring command = L"\"" + std::wstring(path) + L"\" " + widen(kHoldForegroundArg);
    STARTUPINFOW startup = {};
    startup.cb = sizeof(startup);
    require(CreateProcessW(nullptr, command.data(), nullptr, nullptr, FALSE, 0, nullptr, nullptr, &startup, &other_process) != 0, "start the foreground process");
}

void stopOtherProcess() {
    if (!other_process.hProcess) return;
    TerminateProcess(other_process.hProcess, 0);
    WaitForSingleObject(other_process.hProcess, 5000);
    CloseHandle(other_process.hProcess);
    CloseHandle(other_process.hThread);
    other_process = {};
}

/* The rest of the phases, with the app window hidden as they expect. */
void finishActivation() {
    stopOtherProcess();
    ShowWindow(appWindow(1), SW_HIDE);
    phase.store(kPhaseOwned);
    requestOpen(1, 1);
}

/* One step of the activation phase. */
void advanceActivation() {
    HWND app = appWindow(1);
    switch (activation_step) {
        case kTakeForeground:
            ShowWindow(app, SW_SHOW);
            SetForegroundWindow(app);
            activation_deadline = GetTickCount64() + 2000;
            activation_step = kAwaitForeground;
            return;
        case kAwaitForeground:
            if (GetForegroundWindow() != app || !fixture->app_active) {
                if (GetTickCount64() < activation_deadline) return;
                puts("SKIP (activation): this session cannot give the test the foreground");
                finishActivation();
                return;
            }
            requestMessage(9, 1);
            activation_deadline = GetTickCount64() + 5000;
            activation_step = kAwaitDialog;
            return;
        case kAwaitDialog: {
            /* Other tests may run alongside and take the foreground for a
             * moment: judge the state once the dialog has held it for a
             * few ticks, not the events on the way. */
            HWND dialog = shownDialog(9);
            if (!dialog || GetForegroundWindow() != dialog) {
                dialog_foreground_ticks = -1;
                if (GetTickCount64() < activation_deadline) return;
                puts("SKIP (activation): the dialog did not keep the foreground");
                native_sdk_windows_cancel_dialog(fixture, 9);
                activation_step = kAwaitCancel;
                return;
            }
            if (dialog_foreground_ticks < 0) {
                dialog_foreground_ticks = timer_ticks;
                return;
            }
            if (timer_ticks < dialog_foreground_ticks + 3) return;
            require(fixture->app_active, "the app's own dialog does not deactivate the app");
            deactivated_before_switch = deactivated_events;
            startOtherProcess();
            activation_deadline = GetTickCount64() + 3000;
            activation_step = kAwaitOtherProcess;
            return;
        }
        case kAwaitOtherProcess:
            if (foregroundProcess() != other_process.dwProcessId) {
                if (GetTickCount64() < activation_deadline) return;
                puts("SKIP (activation): the other process did not get the foreground");
                native_sdk_windows_cancel_dialog(fixture, 9);
                activation_step = kAwaitCancel;
                return;
            }
            activation_deadline = GetTickCount64() + 2000;
            activation_step = kAwaitDeactivation;
            return;
        case kAwaitDeactivation: {
            const DWORD owner = foregroundProcess();
            if (owner != 0 && owner != GetCurrentProcessId() && !fixture->app_active && deactivated_events > deactivated_before_switch) {
                native_sdk_windows_cancel_dialog(fixture, 9);
                activation_step = kAwaitCancel;
                return;
            }
            require(GetTickCount64() < activation_deadline, "another process taking the foreground from the app's dialog deactivates the app");
            return;
        }
        case kAwaitCancel:
            if (!finished(9)) return;
            requireResult(9, kDialogCancelled, "the activation phase's dialog reports cancelled");
            finishActivation();
            return;
    }
}

/* The other process: a window that takes the foreground until the test
 * ends it. */
int holdForeground() {
    WNDCLASSW window_class = {};
    window_class.lpfnWndProc = DefWindowProcW;
    window_class.hInstance = GetModuleHandleW(nullptr);
    window_class.lpszClassName = L"NativeSdkDialogTestForeground";
    RegisterClassW(&window_class);
    HWND window = CreateWindowExW(0, window_class.lpszClassName, L"Dialog Test Foreground", WS_OVERLAPPEDWINDOW | WS_VISIBLE,
                                  CW_USEDEFAULT, CW_USEDEFAULT, 240, 160, nullptr, nullptr, window_class.hInstance, nullptr);
    if (!window) return 1;
    SetForegroundWindow(window);
    const ULONGLONG until = GetTickCount64() + 30000;
    MSG message;
    while (GetTickCount64() < until) {
        while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) DispatchMessageW(&message);
        Sleep(10);
    }
    return 0;
}

void requireResult(uint64_t id, int outcome, const char *message) {
    require(finished(id), message);
    require(results[id].outcome == outcome, message);
}

/* One step of the current phase, every 20 ms. */
void CALLBACK advance(HWND, UINT, UINT_PTR, DWORD) {
    switch (phase.load()) {
        case kPhaseOwned: {
            if (finished(1)) {
                requireResult(1, kDialogCancelled, "the cancelled dialog reports cancelled");
                require(IsWindowEnabled(appWindow(1)), "the owner is enabled again once the dialog is gone");
                phase.store(kPhaseEarly);
                requestMessage(2, 1);
                native_sdk_windows_cancel_dialog(fixture, 2);
                requestOpen(3, 0);
                native_sdk_windows_cancel_dialog(fixture, 3);
                return;
            }
            if (cancel_sent || !shownDialog(1)) return;
            if (ticks_when_shown < 0) {
                ticks_when_shown = timer_ticks;
                require(!IsWindowEnabled(appWindow(1)), "the owner is disabled while its dialog shows");
                return;
            }
            if (timer_ticks < ticks_when_shown + 3) return;
            cancel_sent = true;
            native_sdk_windows_cancel_dialog(fixture, 1);
            return;
        }
        case kPhaseEarly:
            if (!finished(2) || !finished(3)) return;
            requireResult(2, kDialogCancelled, "a message dialog cancelled before it showed reports cancelled");
            requireResult(3, kDialogCancelled, "an open dialog cancelled before it showed reports cancelled");
            phase.store(kPhaseButton);
            requestMessage(4, 1);
            return;
        case kPhaseButton: {
            if (finished(4)) {
                requireResult(4, kDialogSelected, "a pressed button reports selected");
                require(results[4].button == 1, "the second button");
                phase.store(kPhaseSave);
                requestSave(5);
                return;
            }
            HWND dialog = shownDialog(4);
            if (dialog) PostMessageW(dialog, TDM_CLICK_BUTTON, 101, 0);
            return;
        }
        case kPhaseSave: {
            if (finished(5)) {
                requireResult(5, kDialogSelected, "an accepted save dialog reports selected");
                require(results[5].count == 1, "one path");
                const std::string &path = result_paths[5];
                require(path.size() > save_name.size() && path.compare(path.size() - save_name.size(), save_name.size(), save_name) == 0, "the default name was chosen");
                phase.store(kPhaseClose);
                require(native_sdk_windows_create_window(fixture, 2, "Second", 6, "second", 6, 0, 0, 200, 150, 0, 0, 0, 1, 0, 0, 0, 2, 0) == 1, "second window");
                requestOpen(6, 2);
                return;
            }
            HWND dialog = shownDialog(5);
            if (dialog) PostMessageW(dialog, WM_COMMAND, IDOK, 0);
            return;
        }
        case kPhaseClose: {
            if (finished(6)) {
                requireResult(6, kDialogCancelled, "a closed window's dialog reports cancelled");
                phase.store(kPhaseParentless);
                cancel_sent = false;
                requestOpen(7, 0);
                return;
            }
            HWND second = appWindow(2);
            if (second && shownDialog(6)) DestroyWindow(second);
            return;
        }
        case kPhaseParentless:
            if (finished(7)) {
                requireResult(7, kDialogCancelled, "the parentless dialog reports cancelled");
                phase.store(kPhaseTeardown);
                requestOpen(8, 1);
                return;
            }
            if (cancel_sent || !shownDialog(7)) return;
            require(IsWindowEnabled(appWindow(1)), "a parentless dialog leaves the app window enabled");
            cancel_sent = true;
            native_sdk_windows_cancel_dialog(fixture, 7);
            return;
        case kPhaseActivation:
            advanceActivation();
            return;
        case kPhaseTeardown:
            if (teardown_thread != 0 || !shownDialog(8)) return;
            teardown_thread = dialogThread(8);
            native_sdk_windows_stop(fixture);
            return;
        default:
            return;
    }
}

void event(void *, const WindowsEvent *incoming) {
    switch (incoming->kind) {
        case kStart:
            KillTimer(appWindow(1), kFrameTimerId);
            native_sdk_windows_start_timer(fixture, kAppTimerId, 50ull * 1000000ull, 1);
            require(SetTimer(nullptr, 0, 20, advance) != 0, "phase timer");
            break;
        case kTimer:
            if (incoming->timer_id == kAppTimerId) timer_ticks += 1;
            break;
        case kAppDeactivated:
            deactivated_events += 1;
            break;
        case kWake: {
            char buffer[4096];
            WindowsDialogResult result = {};
            while (native_sdk_windows_poll_dialog_result(fixture, buffer, sizeof(buffer), &result) == 1) {
                require(results.count(result.id) == 0, "each dialog reports once");
                results[result.id] = result;
                result_paths[result.id] = std::string(buffer, result.bytes_written);
            }
            break;
        }
        default:
            break;
    }
}

} // namespace

int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], kHoldForegroundArg) == 0) return holdForeground();
    checkDismissalButtons();
    HANDLE done = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    require(done != nullptr, "watchdog event");
    std::thread watchdog([done] {
        if (WaitForSingleObject(done, 60000) != WAIT_OBJECT_0) {
            fprintf(stderr, "FAIL: stalled in %s\n", kPhaseNames[phase.load()]);
            TerminateProcess(GetCurrentProcess(), 1);
        }
    });
    fixture = native_sdk_windows_create(
        "dialog-test", 11, "Dialog Test", 11,
        "dev.native-sdk.dialog-test", sizeof("dev.native-sdk.dialog-test") - 1,
        nullptr, 0, "main", 4, 0, 0, 320, 240,
        0, 0, 0, 1, 0, 0, 0, 2, 0);
    require(fixture != nullptr, "create host");
    native_sdk_windows_run(fixture, event, nullptr);
    require(phase.load() == kPhaseTeardown && teardown_thread != 0, "the loop reached teardown with a dialog open");

    const ULONGLONG destroy_started = GetTickCount64();
    native_sdk_windows_destroy(fixture);
    require(GetTickCount64() - destroy_started < 1000, "destroying the host does not wait for its dialogs");
    HWND left = nullptr;
    for (int attempt = 0; attempt < 250; ++attempt) {
        left = nullptr;
        EnumThreadWindows(teardown_thread, findAnyDialog, reinterpret_cast<LPARAM>(&left));
        if (!left) break;
        Sleep(20);
    }
    require(left == nullptr, "the open dialog closed after the host went away");
    phase.store(kPhaseDone);

    SetEvent(done);
    watchdog.join();
    CloseHandle(done);
    puts("PASS: Windows asynchronous dialogs");
    return 0;
}
