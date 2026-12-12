/* App assets with Range requests in system WebViews: the view loads its
 * page from an asset root in a temporary folder through the host's zero://
 * scheme handler, the way an app's packaged assets load. The page checks:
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
 *  4. Open-ended ranges are answered whole, streamed in chunks: bytes=0-
 *     of a 22 MB WAV is all of it.
 *  5. An <audio> element loads that WAV, seeks near its end and plays on
 *     from there; AVFoundation asks for a range from the middle of the
 *     file (the handler's requests are recorded and checked).
 *
 * A watchdog names the step that stalled. */
#import "appkit_host.m"
#import <objc/runtime.h>

native_sdk_update_verify_result_t native_sdk_update_verify_feed(
    const char *envelope, size_t envelope_len,
    const char *public_key, size_t public_key_len,
    const char *bundle_id, size_t bundle_id_len,
    const char *current_version, size_t current_version_len,
    const char *target, size_t target_len,
    const char *channel, size_t channel_len,
    char *version_out, size_t version_capacity,
    char *archive_url_out, size_t archive_url_capacity,
    char *release_notes_out, size_t release_notes_capacity) {
    abort();
}
int native_sdk_install_release_applies(const char *installed, const char *candidate, const char *bundle_id,
    const char *keys, const void *envelope, size_t length, uint64_t archive_bytes, const char *digest) {
    abort();
}
int native_sdk_update_verify_archive(const char *path, size_t path_len, uint64_t expected_bytes, const char *sha256, size_t sha256_len) {
    abort();
}

static void fail(NSString *what) {
    NSLog(@"FAIL: %@", what);
    abort();
}

static void check(BOOL condition, NSString *what) {
    if (!condition) fail(what);
}

static void spin(NSTimeInterval seconds) {
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (until.timeIntervalSinceNow > 0) {
        @autoreleasepool {
            NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny
                untilDate:[NSDate dateWithTimeIntervalSinceNow:0.015] inMode:NSDefaultRunLoopMode dequeue:YES];
            if (event) [NSApp sendEvent:event];
        }
    }
}

static void waitFor(NSString *what, NSTimeInterval seconds, BOOL (^ready)(void)) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (!ready()) {
        if (deadline.timeIntervalSinceNow <= 0) fail([@"timed out waiting for " stringByAppendingString:what]);
        spin(0.015);
    }
}

/* The page's checks: run() resolves when every one passes and rejects
 * with the first that does not. Byte i of data.bin is (i * 31 + 7) % 251. */
static NSString *const kPage = @"<!doctype html><meta charset=\"utf-8\"><title>Asset Range Test</title><script>\n"
    "const SIZE = 1000000;\n"
    "const WAV = 22050044;\n"
    "function byteAt(i) { return (i * 31 + 7) % 251; }\n"
    "function fail(message) { throw new Error(message); }\n"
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
    "  audio.src = 'tone.wav?media';\n"
    "  await waitFor(audio, 'loadedmetadata', 15000);\n"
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
    "  await media();\n"
    "  return 'pass';\n"
    "}\n"
    "</script>\n";

/* 16-bit stereo PCM at 44.1 kHz: a 440 Hz tone, 125 s long. */
static NSData *toneWav(void) {
    const uint32_t rate = 44100;
    const uint32_t frames = rate * 125;
    const uint32_t dataBytes = frames * 4;
    NSMutableData *out = [NSMutableData dataWithCapacity:44 + dataBytes];
    void (^put)(uint32_t, int) = ^(uint32_t value, int bytes) {
        for (int i = 0; i < bytes; i++) {
            const uint8_t byte = (uint8_t)((value >> (8 * i)) & 0xff);
            [out appendBytes:&byte length:1];
        }
    };
    [out appendBytes:"RIFF" length:4];
    put(36 + dataBytes, 4);
    [out appendBytes:"WAVEfmt " length:8];
    put(16, 4);
    put(1, 2);
    put(2, 2);
    put(rate, 4);
    put(rate * 4, 4);
    put(4, 2);
    put(16, 2);
    [out appendBytes:"data" length:4];
    put(dataBytes, 4);
    int16_t *samples = malloc(dataBytes);
    for (uint32_t i = 0; i < frames; i++) {
        const int16_t sample = (int16_t)(3000.0 * sin(2.0 * M_PI * 440.0 * i / rate));
        samples[2 * i] = sample;
        samples[2 * i + 1] = sample;
    }
    [out appendBytes:samples length:dataBytes];
    free(samples);
    return out;
}

static NSMutableArray<NSString *> *requests;

int main(void) {
    @autoreleasepool {
        requests = [NSMutableArray array];
        NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"native-sdk-asset-range-" stringByAppendingString:NSUUID.UUID.UUIDString]];
        check([NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:NULL], @"asset folder");
        NSMutableData *data = [NSMutableData dataWithLength:1000000];
        uint8_t *bytes = data.mutableBytes;
        for (uint32_t i = 0; i < 1000000; i++) bytes[i] = (uint8_t)((i * 31 + 7) % 251);
        check([[kPage dataUsingEncoding:NSUTF8StringEncoding] writeToFile:[folder stringByAppendingPathComponent:@"index.html"] atomically:NO], @"write index.html");
        check([data writeToFile:[folder stringByAppendingPathComponent:@"data.bin"] atomically:NO], @"write data.bin");
        check([[NSData data] writeToFile:[folder stringByAppendingPathComponent:@"empty.txt"] atomically:NO], @"write empty.txt");
        check([toneWav() writeToFile:[folder stringByAppendingPathComponent:@"tone.wav"] atomically:NO], @"write tone.wav");

        /* Record what the scheme handler is asked for: the URL's last
         * component with its query, and the Range header. */
        SEL start = @selector(webView:startURLSchemeTask:);
        IMP original = method_getImplementation(class_getInstanceMethod(NativeSdkAssetSchemeHandler.class, start));
        method_setImplementation(class_getInstanceMethod(NativeSdkAssetSchemeHandler.class, start),
            imp_implementationWithBlock(^(NativeSdkAssetSchemeHandler *handler, WKWebView *webView, id<WKURLSchemeTask> task) {
                NSURL *url = task.request.URL;
                NSString *name = url.query.length ? [NSString stringWithFormat:@"%@?%@", url.lastPathComponent, url.query] : url.lastPathComponent;
                [requests addObject:[NSString stringWithFormat:@"%@ %@", name, [task.request valueForHTTPHeaderField:@"Range"] ?: @"-"]];
                ((void (*)(id, SEL, WKWebView *, id<WKURLSchemeTask>))original)(handler, start, webView, task);
            }));

        native_sdk_appkit_host_t *handle = native_sdk_appkit_create(
            "asset-range", 11, "Asset Range", 11, "", 0, "", 0, 1, 0, 1,
            "Asset Range", 11, "dev.native.asset-range", 22, "", 0, "main", 4,
            0, 0, 640, 480, 0, 0, 0, 1, 0, 0, 0);
        NativeSdkAppKitHost *host = CFBridgingRelease(handle);
        [host focusWindowWithId:1];
        [host setAllowedNavigationOrigins:@[@"zero://app"] externalURLs:@[] externalAction:0];
        [host loadSource:@"" kind:2 assetRoot:folder entry:@"index.html" origin:@"zero://app" spaFallback:NO windowId:1];
        WKWebView *view = [host ensureMainWebViewForWindowId:1];
        check(view != nil, @"the main WebView");
        waitFor(@"the page", 15, ^BOOL{ return [view.title isEqual:@"Asset Range Test"] && !view.loading; });

        __block BOOL done = NO;
        __block id result;
        __block NSError *failure;
        [view callAsyncJavaScript:@"return await run();" arguments:@{} inFrame:nil inContentWorld:WKContentWorld.pageWorld
            completionHandler:^(id value, NSError *error) {
                result = value;
                failure = error;
                done = YES;
            }];
        waitFor(@"the page's checks", 90, ^BOOL{ return done; });
        if (failure) fail([NSString stringWithFormat:@"the page's checks: %@\nrequests:\n%@", failure.userInfo[@"WKJavaScriptExceptionMessage"] ?: failure, [requests componentsJoinedByString:@"\n"]]);
        check([result isEqual:@"pass"], [NSString stringWithFormat:@"the page's answer %@", result]);

        /* Past the first second of audio: a seek, not the header. */
        BOOL midRange = NO;
        for (NSString *entry in requests) {
            if (![entry hasPrefix:@"tone.wav?media bytes="]) continue;
            const unsigned long long first = strtoull(entry.UTF8String + strlen("tone.wav?media bytes="), NULL, 10);
            if (first > 44100 * 4) midRange = YES;
        }
        if (!midRange) fail([NSString stringWithFormat:@"no range from the middle of the WAV; requests:\n%@", [requests componentsJoinedByString:@"\n"]]);

        [host closeWindowWithId:1];
        [host stop];
        [NSFileManager.defaultManager removeItemAtPath:folder error:NULL];
    }
    puts("PASS: macOS WebView asset Range answers");
    return 0;
}
