/* App assets with Range requests in the Windows host, against a real
 * (hidden) WebView. The production host is compiled in, and the view
 * loads its page from an asset root in a temporary folder, through the
 * same request interception an app's packaged assets use:
 *
 *  1. fetch() of a 1,000,000-byte file: no Range is a 200 with the whole
 *     file; bytes=a-b, bytes=a- and bytes=-n are 206 with that slice and
 *     its Content-Range (an end past the file clamped to it); a range past
 *     the end is 416, its Content-Range naming only the size; two ranges
 *     are a 200 with the whole file; If-Range ignores the range. Every
 *     answer says
 *     Accept-Ranges: bytes and the right Content-Length, and every body is
 *     checked byte for byte.
 *  2. HEAD answers the same status and headers with no body.
 *  3. A missing file is still a 404, and the content type still follows
 *     the extension.
 *  4. WebView2 reads a whole response before the page sees it, so an
 *     open-ended range of a file over 4 MiB is answered with its first
 *     4 MiB; a bounded range is answered whole at any length.
 *  5. An <audio> element loads a 22 MB WAV and seeks near its end: the
 *     engine asks for a range from the middle of the file, gets a 206,
 *     and plays on from the new position. With 200-only answers Chromium
 *     seeks back to the start. A second one plays from the start at 16x
 *     past the first 4 MiB, which takes a request from exactly where the
 *     first answer ended.
 *
 * A second WebResourceRequested handler, added after the host's, records
 * each request's Range header and the host's status. A watchdog names the
 * phase that stalled. */
#include "webview2_host.cpp"

namespace {

template <> struct WebView2HandlerIid<ICoreWebView2ExecuteScriptCompletedHandler> {
    static const GUID &value() { return IID_ICoreWebView2ExecuteScriptCompletedHandler; }
};

constexpr uint64_t kDataSize = 1000000;
constexpr uint32_t kWavRate = 44100;
constexpr uint32_t kWavSeconds = 125;

struct Seen {
    std::string path;
    std::string range;
    int status;
};

std::atomic<int> phase{0};
const char *const kPhaseNames[] = {"waiting for the first document", "running the page's checks", "done"};
Host *fixture = nullptr;
std::vector<Seen> seen;
std::mutex seen_mutex;

void require(bool condition, const char *message) {
    if (condition) return;
    fprintf(stderr, "FAIL (%s): %s\n", kPhaseNames[phase.load()], message);
    fflush(stderr);
    ExitProcess(1);
}

ChildWebView &mainView() {
    auto found = fixture->webviews.find(webViewKey(1, "main"));
    require(found != fixture->webviews.end(), "main view exists");
    return found->second;
}

bool writeFile(const std::wstring &path, const std::string &bytes) {
    HANDLE file = CreateFileW(path.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return false;
    DWORD written = 0;
    const bool ok = WriteFile(file, bytes.data(), static_cast<DWORD>(bytes.size()), &written, nullptr) && written == bytes.size();
    CloseHandle(file);
    return ok;
}

void putLe(std::string &out, uint32_t value, int bytes) {
    for (int i = 0; i < bytes; i++) out.push_back(static_cast<char>((value >> (8 * i)) & 0xff));
}

/* 16-bit stereo PCM: a 440 Hz tone, kWavSeconds long. */
std::string toneWav() {
    const uint32_t frames = kWavRate * kWavSeconds;
    const uint32_t data_bytes = frames * 4;
    std::string out;
    out.reserve(44 + data_bytes);
    out += "RIFF";
    putLe(out, 36 + data_bytes, 4);
    out += "WAVEfmt ";
    putLe(out, 16, 4);
    putLe(out, 1, 2);
    putLe(out, 2, 2);
    putLe(out, kWavRate, 4);
    putLe(out, kWavRate * 4, 4);
    putLe(out, 4, 2);
    putLe(out, 16, 2);
    out += "data";
    putLe(out, data_bytes, 4);
    for (uint32_t i = 0; i < frames; i++) {
        const int16_t sample = static_cast<int16_t>(3000.0 * sin(2.0 * 3.14159265358979 * 440.0 * i / kWavRate));
        putLe(out, static_cast<uint16_t>(sample), 2);
        putLe(out, static_cast<uint16_t>(sample), 2);
    }
    return out;
}

/* The page's checks; it reports "pass" or "fail: <what>" through the
 * bridge. Byte i of data.bin is (i * 31 + 7) % 251. */
const char kPage[] = R"HTML(<!doctype html><meta charset="utf-8"><title>Asset Range Test</title><script>
const SIZE = 1000000;
function byteAt(i) { return (i * 31 + 7) % 251; }
function fail(message) { throw new Error(message); }
async function check(name, url, init, want) {
  const response = await fetch(url, Object.assign({ cache: 'no-store' }, init));
  const headers = response.headers;
  const got = {
    status: response.status,
    acceptRanges: headers.get('Accept-Ranges'),
    contentRange: headers.get('Content-Range'),
    contentLength: headers.get('Content-Length'),
    contentType: headers.get('Content-Type'),
  };
  const body = new Uint8Array(await response.arrayBuffer());
  const where = name + ': ' + JSON.stringify(got) + ' body ' + body.length;
  if (got.status !== want.status) fail(where + ' status');
  if (want.acceptRanges !== undefined && got.acceptRanges !== want.acceptRanges) fail(where + ' Accept-Ranges');
  if (want.contentRange !== undefined && got.contentRange !== want.contentRange) fail(where + ' Content-Range');
  if (want.contentLength !== undefined && got.contentLength !== String(want.contentLength)) fail(where + ' Content-Length');
  if (want.contentType !== undefined && got.contentType !== want.contentType) fail(where + ' Content-Type');
  if (want.bodyLength !== undefined && body.length !== want.bodyLength) fail(where + ' body length');
  if (want.start !== undefined) {
    for (let i = 0; i < body.length; i++) {
      if (body[i] !== byteAt(want.start + i)) fail(where + ' byte ' + i);
    }
  }
  if (want.prefix !== undefined) {
    const text = String.fromCharCode.apply(null, body.subarray(0, want.prefix.length));
    if (text !== want.prefix) fail(where + ' starts with ' + JSON.stringify(text));
  }
}
function range(value) { return { headers: { Range: value } }; }
function waitFor(target, name, ms) {
  return new Promise(function (resolve, reject) {
    const timer = setTimeout(function () { reject(new Error('no ' + name + ' event')); }, ms);
    target.addEventListener(name, function () { clearTimeout(timer); resolve(); }, { once: true });
  });
}
async function media() {
  const audio = new Audio();
  audio.muted = true;
  audio.preload = 'metadata';
  audio.src = 'tone.wav';
  await waitFor(audio, 'loadedmetadata', 15000);
  if (!(Math.abs(audio.duration - 125) < 0.5)) fail('audio duration ' + audio.duration);
  audio.currentTime = 120;
  await waitFor(audio, 'seeked', 15000);
  if (!(audio.currentTime > 119.5)) fail('audio seeked to ' + audio.currentTime);
  const seekable = audio.seekable.length ? audio.seekable.end(audio.seekable.length - 1) : 0;
  if (!(seekable > 124)) fail('audio seekable to ' + seekable);
  await audio.play();
  const started = performance.now();
  while (audio.currentTime < 120.5) {
    if (performance.now() - started > 15000) fail('audio stuck at ' + audio.currentTime);
    await new Promise(function (resolve) { setTimeout(resolve, 50); });
  }
  audio.pause();
  /* Playing past the first 4 MiB answer (about 23.8 s of audio, played
   * at 16x) takes a second request that starts where the first ended. */
  const ahead = new Audio();
  ahead.muted = true;
  ahead.src = 'tone.wav?ahead';
  await waitFor(ahead, 'loadedmetadata', 15000);
  ahead.playbackRate = 16;
  await ahead.play();
  const waited = performance.now();
  while (ahead.currentTime < 30) {
    if (performance.now() - waited > 15000) fail('playback stuck at ' + ahead.currentTime);
    await new Promise(function (resolve) { setTimeout(resolve, 50); });
  }
  ahead.pause();
}
async function run() {
  const W = { status: 200, acceptRanges: 'bytes', contentRange: null, contentLength: SIZE, bodyLength: SIZE, start: 0 };
  await check('no range', 'data.bin', {}, W);
  await check('bytes=0-499', 'data.bin', range('bytes=0-499'), { status: 206, acceptRanges: 'bytes', contentRange: 'bytes 0-499/1000000', contentLength: 500, bodyLength: 500, start: 0 });
  await check('bytes=123456-123465', 'data.bin', range('bytes=123456-123465'), { status: 206, contentRange: 'bytes 123456-123465/1000000', contentLength: 10, bodyLength: 10, start: 123456 });
  await check('bytes=999000-', 'data.bin', range('bytes=999000-'), { status: 206, contentRange: 'bytes 999000-999999/1000000', contentLength: 1000, bodyLength: 1000, start: 999000 });
  await check('bytes=-100', 'data.bin', range('bytes=-100'), { status: 206, contentRange: 'bytes 999900-999999/1000000', bodyLength: 100, start: 999900 });
  await check('bytes=0-', 'data.bin', range('bytes=0-'), { status: 206, contentRange: 'bytes 0-999999/1000000', contentLength: SIZE, bodyLength: SIZE, start: 0 });
  await check('bytes=999990-5000000', 'data.bin', range('bytes=999990-5000000'), { status: 206, contentRange: 'bytes 999990-999999/1000000', bodyLength: 10, start: 999990 });
  await check('bytes=1000000-', 'data.bin', range('bytes=1000000-'), { status: 416, acceptRanges: 'bytes', contentRange: 'bytes */1000000', bodyLength: 0 });
  await check('bytes=2000000-3000000', 'data.bin', range('bytes=2000000-3000000'), { status: 416, contentRange: 'bytes */1000000', bodyLength: 0 });
  await check('bytes=0-9,20-29', 'data.bin', range('bytes=0-9,20-29'), W);
  await check('bytes=9-0', 'data.bin', range('bytes=9-0'), W);
  await check('If-Range', 'data.bin', { headers: { Range: 'bytes=0-9', 'If-Range': '"x"' } }, W);
  await check('HEAD', 'data.bin', { method: 'HEAD' }, { status: 200, acceptRanges: 'bytes', contentLength: SIZE, bodyLength: 0 });
  await check('HEAD bytes=10-19', 'data.bin', { method: 'HEAD', headers: { Range: 'bytes=10-19' } }, { status: 206, contentRange: 'bytes 10-19/1000000', contentLength: 10, bodyLength: 0 });
  await check('HEAD past the end', 'data.bin', { method: 'HEAD', headers: { Range: 'bytes=1000000-' } }, { status: 416, contentRange: 'bytes */1000000', bodyLength: 0 });
  await check('empty file', 'empty.txt', {}, { status: 200, acceptRanges: 'bytes', contentLength: 0, bodyLength: 0 });
  await check('empty file, a range', 'empty.txt', range('bytes=0-'), { status: 416, contentRange: 'bytes */0' });
  await check('missing file', 'missing.bin', {}, { status: 404 });
  await check('wav head', 'tone.wav', range('bytes=0-11'), { status: 206, contentType: 'application/octet-stream', contentLength: 12, bodyLength: 12, prefix: 'RIFF' });
  await check('html', 'index.html', range('bytes=0-14'), { status: 206, contentType: 'text/html', bodyLength: 15, prefix: '<!doctype html>' });
  await check('open-ended, over 4 MiB', 'tone.wav', range('bytes=0-'), { status: 206, contentRange: 'bytes 0-4194303/22050044', contentLength: 4194304, bodyLength: 4194304, prefix: 'RIFF' });
  await check('open-ended from the middle', 'tone.wav', range('bytes=10000000-'), { status: 206, contentRange: 'bytes 10000000-14194303/22050044', bodyLength: 4194304 });
  await check('open-ended near the end', 'tone.wav', range('bytes=20000000-'), { status: 206, contentRange: 'bytes 20000000-22050043/22050044', bodyLength: 2050044 });
  await check('bounded, over 4 MiB', 'tone.wav', range('bytes=0-9999999'), { status: 206, contentRange: 'bytes 0-9999999/22050044', contentLength: 10000000, bodyLength: 10000000 });
  await check('suffix, over 4 MiB', 'tone.wav', range('bytes=-6000000'), { status: 206, contentRange: 'bytes 16050044-22050043/22050044', bodyLength: 6000000 });
  await check('no range, over 4 MiB', 'tone.wav', {}, { status: 200, acceptRanges: 'bytes', contentLength: 22050044, bodyLength: 22050044 });
  await media();
}
window.runChecks = function () {
  run().then(function () { chrome.webview.postMessage('pass'); }, function (error) { chrome.webview.postMessage('fail: ' + error.message); });
};
chrome.webview.postMessage('loaded');
</script>)HTML";

void recordRequests() {
    EventRegistrationToken token = {};
    require(SUCCEEDED(mainView().webview->add_WebResourceRequested(Callback<ICoreWebView2WebResourceRequestedEventHandler>(
        [](ICoreWebView2 *, ICoreWebView2WebResourceRequestedEventArgs *args) -> HRESULT {
            ComPtr<ICoreWebView2WebResourceRequest> request;
            if (FAILED(args->get_Request(&request)) || !request) return S_OK;
            LPWSTR uri = nullptr;
            request->get_Uri(&uri);
            Seen entry;
            entry.path = uri ? narrow(uri) : std::string();
            if (uri) CoTaskMemFree(uri);
            const size_t slash = entry.path.find_last_of('/');
            if (slash != std::string::npos) entry.path = entry.path.substr(slash + 1);
            entry.range = assetRequest(request.Get()).range;
            entry.status = 0;
            ComPtr<ICoreWebView2WebResourceResponse> response;
            if (SUCCEEDED(args->get_Response(&response)) && response) response->get_StatusCode(&entry.status);
            std::lock_guard<std::mutex> lock(seen_mutex);
            seen.push_back(entry);
            return S_OK;
        }).Get(), &token)), "record asset requests");
}

void bridge(void *, uint64_t window_id, const char *label, size_t label_len, const char *message_bytes, size_t message_len, const char *origin_bytes, size_t origin_len) {
    require(window_id == 1 && std::string(label, label_len) == "main", "view identity");
    require(std::string(origin_bytes, origin_len) == "zero://app", "the page speaks for the app's origin");
    const std::string message(message_bytes, message_len);
    if (message == "loaded") {
        require(phase.exchange(1) == 0, "one first document");
        recordRequests();
        require(SUCCEEDED(mainView().webview->ExecuteScript(L"window.runChecks()", Callback<ICoreWebView2ExecuteScriptCompletedHandler>(
            [](HRESULT, LPCWSTR) -> HRESULT { return S_OK; }).Get())), "start the page's checks");
        return;
    }
    if (message != "pass") fprintf(stderr, "page: %s\n", message.c_str());
    require(message == "pass", "the page's checks pass");
    {
        std::lock_guard<std::mutex> lock(seen_mutex);
        bool mid_range = false;
        bool continued = false;
        for (const Seen &entry : seen) {
            if (entry.range.rfind("bytes=", 0) != 0 || entry.status != 206) continue;
            const uint64_t first = strtoull(entry.range.c_str() + 6, nullptr, 10);
            /* Past the first second of audio: a seek, not the header. */
            if (entry.path == "tone.wav" && first > kWavRate * 4) mid_range = true;
            if (entry.path == "tone.wav?ahead" && entry.range == "bytes=4194304-") continued = true;
        }
        if (!mid_range || !continued) {
            for (const Seen &entry : seen) fprintf(stderr, "request %s range \"%s\" -> %d\n", entry.path.c_str(), entry.range.c_str(), entry.status);
        }
        require(mid_range, "the seek asked for a range from the middle of the WAV and got 206");
        require(continued, "buffering ahead asked again from where the first 4 MiB answer ended");
    }
    phase.store(2);
    native_sdk_windows_stop(fixture);
}

std::wstring tempFolder() {
    wchar_t temp[MAX_PATH] = {};
    require(GetTempPathW(MAX_PATH, temp) > 0, "temp path");
    std::wstring folder = std::wstring(temp) + L"native-sdk-asset-range-" + std::to_wstring(GetCurrentProcessId());
    require(CreateDirectoryW(folder.c_str(), nullptr) || GetLastError() == ERROR_ALREADY_EXISTS, "asset folder");
    return folder;
}

std::wstring folder;
std::string folder_utf8;

void event(void *, const WindowsEvent *incoming) {
    if (incoming->kind != kStart) return;
    KillTimer(fixture->windows.find(1)->second.hwnd, kFrameTimerId);
    require(native_sdk_windows_load_window_webview(fixture, 1, nullptr, 0, 2, folder_utf8.data(), folder_utf8.size(), "index.html", 10, "zero://app", 10, 0) == 1, "load WebView");
}

} // namespace

int main() {
    folder = tempFolder();
    folder_utf8 = narrow(folder);
    std::string data;
    data.resize(kDataSize);
    for (uint64_t i = 0; i < kDataSize; i++) data[i] = static_cast<char>((i * 31 + 7) % 251);
    require(writeFile(folder + L"\\index.html", std::string(kPage, sizeof(kPage) - 1)), "write index.html");
    require(writeFile(folder + L"\\data.bin", data), "write data.bin");
    require(writeFile(folder + L"\\empty.txt", std::string()), "write empty.txt");
    require(writeFile(folder + L"\\tone.wav", toneWav()), "write tone.wav");

    HANDLE finished = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    require(finished != nullptr, "watchdog event");
    std::thread watchdog([finished] {
        if (WaitForSingleObject(finished, 90000) != WAIT_OBJECT_0) {
            fprintf(stderr, "FAIL: stalled %s\n", kPhaseNames[phase.load()]);
            fflush(stderr);
            TerminateProcess(GetCurrentProcess(), 1);
        }
    });
    fixture = native_sdk_windows_create(
        "webview-asset-range-test", 24, "WebView Asset Range Test", 24,
        "dev.native-sdk.webview-asset-range-test", sizeof("dev.native-sdk.webview-asset-range-test") - 1,
        nullptr, 0, "main", 4, 0, 0, 640, 480,
        0, 0, 0, 1, 0, 0, 0, 2, 0);
    require(fixture != nullptr, "create host");
    const char origins[] = "zero://app";
    native_sdk_windows_set_security_policy(fixture, origins, sizeof(origins) - 1, nullptr, 0, 0);
    native_sdk_windows_set_bridge_callback(fixture, bridge, nullptr);
    native_sdk_windows_run(fixture, event, nullptr);
    require(phase.load() == 2, "the loop finished every check");
    native_sdk_windows_destroy(fixture);
    for (const wchar_t *name : {L"index.html", L"data.bin", L"empty.txt", L"tone.wav"}) DeleteFileW((folder + L"\\" + name).c_str());
    RemoveDirectoryW(folder.c_str());
    SetEvent(finished);
    watchdog.join();
    CloseHandle(finished);
    puts("PASS: Windows WebView asset Range answers");
    return 0;
}
