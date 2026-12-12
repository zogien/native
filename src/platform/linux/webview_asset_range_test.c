/* App assets with Range requests in the GTK host, against a real
 * WebKitGTK view: gtk_host.c is compiled into this harness, and the view
 * loads its page from an asset root in a temporary folder through the
 * host's zero:// scheme handler, the way an app's packaged assets load.
 * The page checks, and reports through the bridge:
 *
 *  1. fetch() of a 1,000,000-byte file: no Range is a 200 with the whole
 *     file; bytes=a-b, bytes=a- and bytes=-n are 206 with that slice and
 *     its Content-Range (an end past the file clamped to it); a range past
 *     the end is 416, its Content-Range naming only the size; two ranges
 *     are a 200 with the whole file; If-Range ignores the range. Every
 *     answer says Accept-Ranges: bytes and the right Content-Length, and
 *     every body is checked byte for byte.
 *  2. HEAD answers the same status and headers with no body.
 *  3. A missing file still fails to load, and the content type still
 *     follows the extension.
 *  4. Open-ended ranges are answered whole here (the body streams from
 *     the file, so nothing caps it): bytes=0- of a 22 MB WAV is all of
 *     it.
 *  5. An <audio> element loads that WAV, seeks near its end and plays on
 *     from there: GStreamer asks for a range from the middle of the file,
 *     and a 200 answer to that is a playback error. Released WebKitGTK
 *     (2.52.6 checked) plays no media from a custom scheme at all: its
 *     GStreamer player refuses protocols other than http(s), blob, data
 *     and file before loading anything (WebKit bug 146351, fixed upstream
 *     by c68b90bb on 2026-12-11). On WebKitGTK 2.52 or older a media
 *     element refused that way skips the media check, loudly, and the rest
 *     still has to pass; on a later one the media check has to pass.
 *
 * Run it on a display inside a session bus, e.g.
 * GDK_BACKEND=x11 xvfb-run -a dbus-run-session -- <exe>, where WebKit's
 * sandbox can start. Exit status 0 means every check passed. */
#include "gtk_host.c"

static native_sdk_gtk_host_t *test_host;
static char *folder;
static int passed;

/* The page's checks; it reports "pass" or "fail: <what>". Byte i of
 * data.bin is (i * 31 + 7) % 251. */
static const char page[] =
    "<!doctype html><meta charset=\"utf-8\"><title>Asset Range Test</title><script>\n"
    "const SIZE = 1000000;\n"
    "const WAV = 22050044;\n"
    "function byteAt(i) { return (i * 31 + 7) % 251; }\n"
    "function fail(message) { throw new Error(message); }\n"
    "function post(message) { window.webkit.messageHandlers.nativeSdkBridge.postMessage(message); }\n"
    "async function check(name, url, init, want) {\n"
    "  const response = await fetch(url, Object.assign({ cache: 'no-store' }, init));\n"
    "  const headers = response.headers;\n"
    "  const got = { status: response.status, acceptRanges: headers.get('Accept-Ranges'), contentRange: headers.get('Content-Range'),\n"
    "    contentLength: headers.get('Content-Length'), contentType: headers.get('Content-Type') };\n"
    "  const body = new Uint8Array(await response.arrayBuffer());\n"
    "  const where = name + ': ' + JSON.stringify(got) + ' body ' + body.length;\n"
    "  if (got.status !== want.status) fail(where + ' status');\n"
    "  if (want.acceptRanges !== undefined && got.acceptRanges !== want.acceptRanges) fail(where + ' Accept-Ranges');\n"
    "  if (want.contentRange !== undefined && got.contentRange !== want.contentRange) fail(where + ' Content-Range');\n"
    "  if (want.contentLength !== undefined && got.contentLength !== String(want.contentLength)) fail(where + ' Content-Length');\n"
    "  if (want.contentType !== undefined && got.contentType !== want.contentType) fail(where + ' Content-Type');\n"
    "  if (want.bodyLength !== undefined && body.length !== want.bodyLength) fail(where + ' body length');\n"
    "  if (want.start !== undefined) {\n"
    "    for (let i = 0; i < body.length; i++) { if (body[i] !== byteAt(want.start + i)) fail(where + ' byte ' + i); }\n"
    "  }\n"
    "  if (want.prefix !== undefined) {\n"
    "    const text = String.fromCharCode.apply(null, body.subarray(0, want.prefix.length));\n"
    "    if (text !== want.prefix) fail(where + ' starts with ' + JSON.stringify(text));\n"
    "  }\n"
    "}\n"
    "function range(value) { return { headers: { Range: value } }; }\n"
    "function waitFor(target, name, ms) {\n"
    "  return new Promise(function (resolve, reject) {\n"
    "    const timer = setTimeout(function () { reject(new Error('no ' + name + ' event')); }, ms);\n"
    "    target.addEventListener(name, function () { clearTimeout(timer); resolve(); }, { once: true });\n"
    "    target.addEventListener('error', function () { clearTimeout(timer); reject(new Error(name + ': media error ' + (target.error && target.error.code))); }, { once: true });\n"
    "  });\n"
    "}\n"
    "async function media() {\n"
    "  const audio = new Audio();\n"
    "  audio.muted = true;\n"
    "  audio.preload = 'metadata';\n"
    "  audio.src = 'tone.wav';\n"
    "  try { await waitFor(audio, 'loadedmetadata', 15000); } catch (error) {\n"
    "    if (audio.error && audio.error.code === MediaError.MEDIA_ERR_SRC_NOT_SUPPORTED && audio.networkState === HTMLMediaElement.NETWORK_NO_SOURCE) return 'media skipped';\n"
    "    throw error;\n"
    "  }\n"
    "  if (!(Math.abs(audio.duration - 125) < 0.5)) fail('audio duration ' + audio.duration);\n"
    "  audio.currentTime = 120;\n"
    "  await waitFor(audio, 'seeked', 15000);\n"
    "  if (!(audio.currentTime > 119.5)) fail('audio seeked to ' + audio.currentTime);\n"
    "  const seekable = audio.seekable.length ? audio.seekable.end(audio.seekable.length - 1) : 0;\n"
    "  if (!(seekable > 124)) fail('audio seekable to ' + seekable);\n"
    "  await audio.play();\n"
    "  const started = performance.now();\n"
    "  while (audio.currentTime < 120.5) {\n"
    "    if (audio.error) fail('audio error ' + audio.error.code + ' at ' + audio.currentTime);\n"
    "    if (performance.now() - started > 15000) fail('audio stuck at ' + audio.currentTime);\n"
    "    await new Promise(function (resolve) { setTimeout(resolve, 50); });\n"
    "  }\n"
    "  audio.pause();\n"
    "  return 'pass';\n"
    "}\n"
    "async function missing() {\n"
    "  try { await fetch('missing.bin', { cache: 'no-store' }); } catch (error) { return; }\n"
    "  fail('a missing file loaded');\n"
    "}\n"
    "async function run() {\n"
    "  const W = { status: 200, acceptRanges: 'bytes', contentRange: null, contentLength: SIZE, bodyLength: SIZE, start: 0 };\n"
    "  await check('no range', 'data.bin', {}, W);\n"
    "  await check('bytes=0-499', 'data.bin', range('bytes=0-499'), { status: 206, acceptRanges: 'bytes', contentRange: 'bytes 0-499/1000000', contentLength: 500, bodyLength: 500, start: 0 });\n"
    "  await check('bytes=123456-123465', 'data.bin', range('bytes=123456-123465'), { status: 206, contentRange: 'bytes 123456-123465/1000000', contentLength: 10, bodyLength: 10, start: 123456 });\n"
    "  await check('bytes=999000-', 'data.bin', range('bytes=999000-'), { status: 206, contentRange: 'bytes 999000-999999/1000000', contentLength: 1000, bodyLength: 1000, start: 999000 });\n"
    "  await check('bytes=-100', 'data.bin', range('bytes=-100'), { status: 206, contentRange: 'bytes 999900-999999/1000000', bodyLength: 100, start: 999900 });\n"
    "  await check('bytes=0-', 'data.bin', range('bytes=0-'), { status: 206, contentRange: 'bytes 0-999999/1000000', contentLength: SIZE, bodyLength: SIZE, start: 0 });\n"
    "  await check('bytes=999990-5000000', 'data.bin', range('bytes=999990-5000000'), { status: 206, contentRange: 'bytes 999990-999999/1000000', bodyLength: 10, start: 999990 });\n"
    "  await check('bytes=1000000-', 'data.bin', range('bytes=1000000-'), { status: 416, acceptRanges: 'bytes', contentRange: 'bytes */1000000', bodyLength: 0 });\n"
    "  await check('bytes=2000000-3000000', 'data.bin', range('bytes=2000000-3000000'), { status: 416, contentRange: 'bytes */1000000', bodyLength: 0 });\n"
    "  await check('bytes=0-9,20-29', 'data.bin', range('bytes=0-9,20-29'), W);\n"
    "  await check('bytes=9-0', 'data.bin', range('bytes=9-0'), W);\n"
    "  await check('If-Range', 'data.bin', { headers: { Range: 'bytes=0-9', 'If-Range': '\"x\"' } }, W);\n"
    "  await check('HEAD', 'data.bin', { method: 'HEAD' }, { status: 200, acceptRanges: 'bytes', contentLength: SIZE, bodyLength: 0 });\n"
    "  await check('HEAD bytes=10-19', 'data.bin', { method: 'HEAD', headers: { Range: 'bytes=10-19' } }, { status: 206, contentRange: 'bytes 10-19/1000000', contentLength: 10, bodyLength: 0 });\n"
    "  await check('HEAD past the end', 'data.bin', { method: 'HEAD', headers: { Range: 'bytes=1000000-' } }, { status: 416, contentRange: 'bytes */1000000', bodyLength: 0 });\n"
    "  await check('empty file', 'empty.txt', {}, { status: 200, acceptRanges: 'bytes', contentLength: 0, bodyLength: 0 });\n"
    "  await check('empty file, a range', 'empty.txt', range('bytes=0-'), { status: 416, contentRange: 'bytes */0' });\n"
    "  await missing();\n"
    "  await check('wav head', 'tone.wav', range('bytes=0-11'), { status: 206, contentType: 'application/octet-stream', contentLength: 12, bodyLength: 12, prefix: 'RIFF' });\n"
    "  await check('html', 'index.html', range('bytes=0-14'), { status: 206, contentType: 'text/html', bodyLength: 15, prefix: '<!doctype html>' });\n"
    "  await check('open-ended, whole', 'tone.wav', range('bytes=0-'), { status: 206, contentRange: 'bytes 0-22050043/22050044', contentLength: WAV, bodyLength: WAV, prefix: 'RIFF' });\n"
    "  await check('open-ended from the middle', 'tone.wav', range('bytes=10000000-'), { status: 206, contentRange: 'bytes 10000000-22050043/22050044', bodyLength: WAV - 10000000 });\n"
    "  return media();\n"
    "}\n"
    "run().then(post, function (error) { post('fail: ' + error.message); });\n"
    "</script>\n";

static void on_bridge(void *context, uint64_t window_id, const char *label, size_t label_len, const char *message, size_t message_len, const char *origin, size_t origin_len) {
    (void)context;
    (void)window_id;
    (void)label;
    (void)label_len;
    const int refused = message_len == 13 && memcmp(message, "media skipped", 13) == 0;
    const int skipped = refused && webkit_get_major_version() == 2 && webkit_get_minor_version() <= 52;
    if (refused && !skipped) fprintf(stderr, "this WebKitGTK refused the media element; it should play custom-scheme media\n");
    const int pass = (message_len == 4 && memcmp(message, "pass", 4) == 0) || skipped;
    const int own_origin = origin_len == 10 && memcmp(origin, "zero://app", 10) == 0;
    if (skipped) {
        fprintf(stderr, "SKIP: WebKitGTK %u.%u.%u plays no media from a custom scheme (WebKit bug 146351); the media check did not run\n",
                webkit_get_major_version(), webkit_get_minor_version(), webkit_get_micro_version());
    }
    if (!pass) fprintf(stderr, "page: %.*s\n", (int)message_len, message);
    if (!own_origin) fprintf(stderr, "page origin: %.*s\n", (int)origin_len, origin);
    passed = pass && own_origin;
    native_sdk_gtk_stop(test_host);
}

static void on_event(void *context, const native_sdk_gtk_event_t *event) {
    (void)context;
    if (event->kind != NATIVE_SDK_GTK_EVENT_START) return;
    native_sdk_gtk_load_window_webview(test_host, 1, "", 0, 2, folder, strlen(folder), "index.html", 10, "zero://app", 10, 0);
}

static gboolean on_watchdog(gpointer data) {
    (void)data;
    fprintf(stderr, "asset range test: the page never reported\n");
    exit(1);
    return G_SOURCE_REMOVE;
}

static void put_le(GString *out, uint32_t value, int bytes) {
    for (int i = 0; i < bytes; i++) g_string_append_c(out, (char)((value >> (8 * i)) & 0xff));
}

/* 16-bit stereo PCM at 44.1 kHz: a 440 Hz tone, 125 s long. */
static GString *tone_wav(void) {
    const uint32_t rate = 44100;
    const uint32_t frames = rate * 125;
    const uint32_t data_bytes = frames * 4;
    GString *out = g_string_sized_new(44 + data_bytes);
    g_string_append(out, "RIFF");
    put_le(out, 36 + data_bytes, 4);
    g_string_append(out, "WAVEfmt ");
    put_le(out, 16, 4);
    put_le(out, 1, 2);
    put_le(out, 2, 2);
    put_le(out, rate, 4);
    put_le(out, rate * 4, 4);
    put_le(out, 4, 2);
    put_le(out, 16, 2);
    g_string_append(out, "data");
    put_le(out, data_bytes, 4);
    for (uint32_t i = 0; i < frames; i++) {
        const int16_t sample = (int16_t)(3000.0 * sin(2.0 * G_PI * 440.0 * i / rate));
        put_le(out, (uint16_t)sample, 2);
        put_le(out, (uint16_t)sample, 2);
    }
    return out;
}

static int write_asset(const char *name, const char *bytes, gssize len) {
    char *path = g_build_filename(folder, name, NULL);
    const int ok = g_file_set_contents(path, bytes, len, NULL);
    g_free(path);
    return ok;
}

static void remove_asset(const char *name) {
    char *path = g_build_filename(folder, name, NULL);
    g_unlink(path);
    g_free(path);
}

int main(void) {
    folder = g_dir_make_tmp("native-sdk-asset-range-XXXXXX", NULL);
    if (!folder) {
        fprintf(stderr, "asset range test: no temporary folder\n");
        return 1;
    }
    char *data = g_malloc(1000000);
    for (uint32_t i = 0; i < 1000000; i++) data[i] = (char)((i * 31 + 7) % 251);
    GString *wav = tone_wav();
    const int written = write_asset("index.html", page, (gssize)(sizeof(page) - 1)) &&
        write_asset("data.bin", data, 1000000) &&
        write_asset("empty.txt", "", 0) &&
        write_asset("tone.wav", wav->str, (gssize)wav->len);
    g_free(data);
    g_string_free(wav, TRUE);
    if (!written) {
        fprintf(stderr, "asset range test: could not write the assets\n");
        return 1;
    }

    test_host = native_sdk_gtk_create("asset-range-test", strlen("asset-range-test"), "Asset Range Test", strlen("Asset Range Test"),
                                      "dev.native_sdk.asset_range_test", strlen("dev.native_sdk.asset_range_test"),
                                      "", 0, "main", 4, 0, 0, 640, 480, 0, 0, 0, 1, 0, 0, 0, 2, 0);
    if (!test_host) {
        fprintf(stderr, "asset range test: host create failed\n");
        return 1;
    }
    native_sdk_gtk_set_security_policy(test_host, "zero://app", 10, "", 0, 0);
    native_sdk_gtk_set_bridge_callback(test_host, on_bridge, NULL);
    g_timeout_add_seconds(90, on_watchdog, NULL);
    native_sdk_gtk_run(test_host, on_event, NULL);
    native_sdk_gtk_destroy(test_host);

    remove_asset("index.html");
    remove_asset("data.bin");
    remove_asset("empty.txt");
    remove_asset("tone.wav");
    g_rmdir(folder);
    g_free(folder);
    if (!passed) return 1;
    puts("PASS: GTK WebView asset Range answers");
    return 0;
}
