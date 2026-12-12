/* The WebView engine version the macOS hosts report.
 *
 * The formats both hosts share (web_engine_version.h), from made-up
 * values: WebKit's CFBundleVersion when it extends the short version,
 * the short version alone, both when they disagree; Chromium's version
 * then CEF's; nothing when the inputs are unknown or the buffer is too
 * small.
 *
 * Then the production AppKit host: its answer is WebKit.framework's
 * version as the framework's own Info.plist on disk records it, read
 * before any WebView exists; and a page's window.zero.platform.webEngine()
 * sends the bridge command native-sdk.platform.webEngine with an empty
 * payload. The CEF host's cef_version_info reading needs the CEF runtime
 * and is checked in an app run instead. */
#import "appkit_host.m"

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

static NSString *webkitText(const char *short_version, const char *build) {
    char buffer[128];
    const size_t length = native_sdk_format_webkit_version(short_version, build, buffer, sizeof(buffer));
    return [[NSString alloc] initWithBytes:buffer length:length encoding:NSUTF8StringEncoding];
}

static NSString *chromiumText(int major, int minor, int build, int patch, int cef_major, int cef_minor, int cef_patch, size_t capacity) {
    char buffer[128];
    const int chrome[4] = { major, minor, build, patch };
    const int cef[3] = { cef_major, cef_minor, cef_patch };
    const size_t length = native_sdk_format_chromium_version(chrome, cef, buffer, capacity);
    return [[NSString alloc] initWithBytes:buffer length:length encoding:NSUTF8StringEncoding];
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

static void waitFor(NSString *what, BOOL (^ready)(void)) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:15];
    while (!ready()) {
        if (deadline.timeIntervalSinceNow <= 0) fail([@"timed out waiting for " stringByAppendingString:what]);
        spin(0.015);
    }
}

static NSMutableArray<NSString *> *messages;

static void bridge(void *context, uint64_t window_id, const char *label, size_t label_len, const char *message, size_t message_len, const char *origin, size_t origin_len) {
    (void)context;
    (void)window_id;
    (void)label;
    (void)label_len;
    (void)origin;
    (void)origin_len;
    [messages addObject:[[NSString alloc] initWithBytes:message length:message_len encoding:NSUTF8StringEncoding] ?: @""];
}

int main(void) {
    @autoreleasepool {
        check([webkitText("22625", "22625.1.29.11.28") isEqual:@"22625.1.29.11.28"], @"a build that extends the short version");
        check([webkitText("22625", "22625") isEqual:@"22625"], @"a build equal to the short version");
        check([webkitText("22625", "122625.1") isEqual:@"22625 (122625.1)"], @"a build that does not extend the short version");
        check([webkitText("", "22625.1.29") isEqual:@"22625.1.29"], @"only a build");
        check([webkitText("22625", "") isEqual:@"22625"], @"only a short version");
        check([webkitText(NULL, NULL) isEqual:@""], @"nothing known");
        check([chromiumText(144, 0, 7559, 59, 144, 0, 6, 128) isEqual:@"144.0.7559.59 (CEF 144.0.6)"], @"Chromium, then CEF");
        check([chromiumText(0, 0, 0, 0, 144, 0, 6, 128) isEqual:@""], @"an unknown Chromium version");
        check([chromiumText(144, 0, 7559, 59, 144, 0, 6, 8) isEqual:@""], @"a buffer too small");

        /* The framework's Info.plist, read from disk without NSBundle. */
        NSString *framework = [NSBundle bundleWithIdentifier:@"com.apple.WebKit"].bundlePath;
        check(framework.length > 0, @"WebKit.framework is loaded");
        NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:[framework stringByAppendingPathComponent:@"Resources/Info.plist"]];
        check(plist != nil, @"WebKit.framework's Info.plist");
        NSString *shortVersion = plist[@"CFBundleShortVersionString"];
        NSString *build = plist[@"CFBundleVersion"];
        check(shortVersion.length > 0 && build.length > 0, @"WebKit records both versions");

        native_sdk_appkit_host_t *handle = native_sdk_appkit_create(
            "engine-version", 14, "Engine version", 14, "", 0, "", 0, 1, 0, 1,
            "Engine version", 14, "dev.native.engine-version", 25, "", 0, "main", 4,
            0, 0, 640, 480, 0, 0, 0, 1, 0, 0, 0);
        NativeSdkAppKitHost *host = CFBridgingRelease(handle);

        char buffer[128];
        size_t length = 999;
        check(native_sdk_appkit_web_engine_version(handle, buffer, sizeof(buffer), &length) == 1, @"the host answers");
        NSString *reported = [[NSString alloc] initWithBytes:buffer length:length encoding:NSUTF8StringEncoding];
        check([reported isEqual:webkitText(shortVersion.UTF8String, build.UTF8String)], [NSString stringWithFormat:@"WebKit's version, got %@", reported]);
        check([reported hasPrefix:[shortVersion stringByAppendingString:@"."]] || [reported isEqual:shortVersion] || [reported hasPrefix:[shortVersion stringByAppendingString:@" ("]],
            [NSString stringWithFormat:@"the version starts with the short version %@, got %@", shortVersion, reported]);
        check(native_sdk_appkit_web_engine_version(handle, NULL, sizeof(buffer), &length) == 0, @"no buffer");
        check(native_sdk_appkit_web_engine_version(handle, buffer, sizeof(buffer), NULL) == 0, @"no length");
        printf("WebKit %s\n", reported.UTF8String);

        messages = [NSMutableArray array];
        native_sdk_appkit_set_bridge_callback(handle, bridge, NULL);
        [host focusWindowWithId:1];
        [host setAllowedNavigationOrigins:@[@"https://engine-version.invalid"] externalURLs:@[] externalAction:0];
        WKWebView *view = [host ensureMainWebViewForWindowId:1];
        [view loadHTMLString:@"<title>Engine version</title>" baseURL:[NSURL URLWithString:@"https://engine-version.invalid/"]];
        waitFor(@"the page", ^BOOL{ return [view.title isEqual:@"Engine version"] && !view.loading; });
        __block BOOL evaluated = NO;
        [view evaluateJavaScript:@"typeof window.zero.platform.webEngine === 'function' && (window.zero.platform.webEngine(), true)"
               completionHandler:^(id result, NSError *error) {
                   check(error == nil && [result isEqual:@YES], [NSString stringWithFormat:@"window.zero.platform.webEngine is a function: %@ %@", result, error]);
                   evaluated = YES;
               }];
        waitFor(@"the script", ^BOOL{ return evaluated; });
        waitFor(@"the bridge message", ^BOOL{ return messages.count > 0; });
        NSDictionary *sent = [NSJSONSerialization JSONObjectWithData:[messages.lastObject dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
        check([sent[@"command"] isEqual:@"native-sdk.platform.webEngine"], [@"the bridge command, got " stringByAppendingString:messages.lastObject]);
        check([sent[@"payload"] isKindOfClass:[NSDictionary class]] && [sent[@"payload"] count] == 0, @"an empty payload");

        [host closeWindowWithId:1];
        [host stop];
    }
    puts("PASS: macOS WebView engine version");
    return 0;
}
