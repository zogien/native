/* The clipboard against the production Windows host, with another thread
 * standing in for the programs that open the clipboard for a moment all
 * the time (clipboard managers, the clipboard history service, Remote
 * Desktop). The thread opens the clipboard with its own window: that
 * keeps every other thread's OpenClipboard failing, as another process
 * does, while a NULL owner would not stop this thread at all.
 *
 *  roundtrip    Text written is read back at once on the same thread.
 *               With a NULL clipboard owner that read came back empty.
 *  empty        A clipboard with nothing in the requested format is an
 *               empty read, not a failure.
 *  unsupported  A MIME type the host does not map is refused as such.
 *  brief        A clipboard held open for a moment is waited out.
 *  held         A clipboard held open past the retries fails the write
 *               and the read instead of reporting success or empty text.
 *  undelivered  A format its owner advertises but does not render is a
 *               failed read.
 *
 * The harness replaces the clipboard's content. When every step passes it
 * puts back the text that was there (up to 64 KiB); anything else is lost,
 * so it is its own step and not part of `zig build test`. Its own opens
 * retry for a second, since the programs above can also hold the clipboard
 * after each of its writes. */
#include "webview2_host.cpp"

#include <thread>

namespace {

const char *step = "roundtrip";
Host *host = nullptr;

void require(bool condition, const char *message) {
    if (condition) return;
    fprintf(stderr, "FAIL (%s): %s\n", step, message);
    ExitProcess(1);
}

int writeText(const std::string &text) {
    return native_sdk_windows_clipboard_write_data(host, "text/plain", 10, text.data(), text.size());
}

size_t readMime(const char *mime, char *buffer, size_t buffer_len) {
    return native_sdk_windows_clipboard_read_data(host, mime, strlen(mime), buffer, buffer_len);
}

bool openPatiently(HWND owner) {
    for (int attempt = 0; attempt < 200; ++attempt) {
        if (OpenClipboard(owner)) return true;
        Sleep(5);
    }
    return false;
}

void emptyClipboard() {
    require(openPatiently(loopWindow(host)), "open the clipboard to empty it");
    EmptyClipboard();
    CloseClipboard();
}

HWND messageWindow() {
    HWND window = CreateWindowExW(0, L"STATIC", L"", 0, 0, 0, 0, 0, HWND_MESSAGE, nullptr, GetModuleHandleW(nullptr), nullptr);
    require(window != nullptr, "a message window");
    return window;
}

// Holds the clipboard open on another thread from construction until
// destruction, or for `hold_ms` when that is not zero.
class ClipboardHolder {
public:
    explicit ClipboardHolder(DWORD hold_ms) {
        opened_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        released_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        require(opened_ && released_, "holder events");
        thread_ = std::thread([this, hold_ms]() {
            HWND window = messageWindow();
            held_ = openPatiently(window);
            SetEvent(opened_);
            if (held_) {
                if (hold_ms > 0) Sleep(hold_ms);
                else WaitForSingleObject(released_, INFINITE);
                CloseClipboard();
            }
            DestroyWindow(window);
        });
        WaitForSingleObject(opened_, INFINITE);
        require(held_, "the holder thread opens the clipboard");
    }

    ~ClipboardHolder() {
        SetEvent(released_);
        thread_.join();
        CloseHandle(opened_);
        CloseHandle(released_);
    }

private:
    HANDLE opened_ = nullptr;
    HANDLE released_ = nullptr;
    bool held_ = false;
    std::thread thread_;
};

// A clipboard owner on its own thread that advertises text and never
// renders it: delayed rendering whose WM_RENDERFORMAT gets no data, as
// when the program that copied fails to produce it. The thread keeps
// pumping messages, so every reader gets that empty answer at once
// instead of holding the clipboard open while it waits.
class UnrenderedTextOwner {
public:
    UnrenderedTextOwner() {
        ready_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        require(ready_ != nullptr, "owner event");
        thread_ = std::thread([this]() {
            thread_id_ = GetCurrentThreadId();
            HWND owner = messageWindow();
            advertised_ = openPatiently(owner);
            if (advertised_) {
                EmptyClipboard();
                SetClipboardData(CF_UNICODETEXT, nullptr);
                CloseClipboard();
            }
            SetEvent(ready_);
            MSG message;
            while (GetMessageW(&message, nullptr, 0, 0) > 0) DispatchMessageW(&message);
            DestroyWindow(owner);
        });
        WaitForSingleObject(ready_, INFINITE);
        require(advertised_, "the owner thread advertises text");
    }

    ~UnrenderedTextOwner() {
        PostThreadMessageW(thread_id_, WM_QUIT, 0, 0);
        thread_.join();
        CloseHandle(ready_);
    }

private:
    HANDLE ready_ = nullptr;
    DWORD thread_id_ = 0;
    bool advertised_ = false;
    std::thread thread_;
};

}  // namespace

int main() {
    host = native_sdk_windows_create(
        "clipboard-test", 14, "Clipboard Test", 14,
        "dev.native-sdk.clipboard-test", sizeof("dev.native-sdk.clipboard-test") - 1,
        nullptr, 0, "main", 4, 0, 0, 320, 240,
        0, 0, 0, 1, 0, 0, 0, 2, 0);
    require(host != nullptr, "create host");

    char saved[65536];
    const size_t saved_len = readMime("text/plain", saved, sizeof(saved));
    const bool restore = saved_len > 0 && saved_len != kClipboardReadFailed && saved_len <= sizeof(saved);
    char buffer[256];

    const std::string text = "native-sdk clipboard test \xe6\xb5\x8b\xe8\xaf\x95";
    require(writeText(text) == 1, "write text");
    require(readMime("text/plain", buffer, sizeof(buffer)) == text.size(), "read the text's length back at once");
    require(memcmp(buffer, text.data(), text.size()) == 0, "read the text back");
    char small[4];
    require(readMime("text/plain", small, sizeof(small)) == text.size(), "a short buffer learns the full length");

    step = "empty";
    emptyClipboard();
    require(readMime("text/plain", buffer, sizeof(buffer)) == 0, "no text is an empty read");
    require(readMime("text/html", buffer, sizeof(buffer)) == 0, "no HTML is an empty read");
    require(writeText(text) == 1, "write text again");
    require(readMime("text/html", buffer, sizeof(buffer)) == 0, "text alone has no HTML");

    step = "unsupported";
    require(native_sdk_windows_clipboard_write_data(host, "image/png", 9, "x", 1) == 0, "an unmapped type is not written");
    require(readMime("image/png", buffer, sizeof(buffer)) == 0, "an unmapped type reads empty");

    // The holder lets go after 5 ms, well inside the host's 25 ms of
    // retries but past its first attempt.
    step = "brief";
    {
        ClipboardHolder holder(5);
        require(writeText(text) == 1, "a write waits out a brief hold");
    }
    {
        ClipboardHolder holder(5);
        require(readMime("text/plain", buffer, sizeof(buffer)) == text.size(), "a read waits out a brief hold");
    }

    step = "held";
    {
        ClipboardHolder holder(0);
        require(writeText("lost") == -1, "a held clipboard fails the write");
        require(readMime("text/plain", buffer, sizeof(buffer)) == kClipboardReadFailed, "a held clipboard fails the read");
    }
    require(readMime("text/plain", buffer, sizeof(buffer)) == text.size(), "the failed write left the earlier text");

    step = "undelivered";
    {
        UnrenderedTextOwner owner;
        require(IsClipboardFormatAvailable(CF_UNICODETEXT) != 0, "the owner advertises text");
        require(readMime("text/plain", buffer, sizeof(buffer)) == kClipboardReadFailed, "unrendered text is a failed read");
        emptyClipboard();
    }

    step = "restore";
    if (restore) require(writeText(std::string(saved, saved_len)) == 1, "put the saved text back");
    else emptyClipboard();
    native_sdk_windows_destroy(host);
    fprintf(stderr, "clipboard-test: all steps passed\n");
    return 0;
}
