/* External links in system WebViews: which URLs a page may hand to the
 * system through security.navigation.external_links.
 *
 * First the host's own list, as setAllowedNavigationOrigins: stores it and
 * the navigation and new-window handlers match it:
 *
 *  - "*" allows http and https URLs, and no custom scheme, mailto:, file:,
 *    javascript:, data: or blob: URL;
 *  - "mailto:*" and exact entries open the schemes they name;
 *  - an exact http(s) entry still allows the other URLs of its origin, an
 *    exact entry of another scheme only itself.
 *
 * Then a page on an ephemeral loopback origin with external_links
 * ["*", "mailto:*"]: navigating the page or calling window.open with a
 * custom scheme opens nothing, while an http(s) URL and the mailto: URL the
 * policy names go to the system once (NSWorkspace's openURL: is replaced,
 * so nothing starts). Every case checks the host was asked about its URL,
 * the view stays on its page and reports no navigation, and the host's
 * new-window notes on stderr are captured into a file and checked line by
 * line. evaluateJavaScript runs as a user gesture, so WebKit's popup
 * blocking lets every request through. */
#import "appkit_host.m"
#import <objc/runtime.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <unistd.h>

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

/* stderr goes to notesPath while the cases run; failures go back to the
 * console first. */
static int consoleFd = -1;
static NSString *notesPath;

static void fail(NSString *what) {
    fflush(stderr);
    if (consoleFd >= 0) dup2(consoleFd, STDERR_FILENO);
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

static void waitFor(NSString *what, BOOL (^ready)(void)) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:15];
    while (!ready()) {
        if (deadline.timeIntervalSinceNow <= 0) fail([@"timed out waiting for " stringByAppendingString:what]);
        spin(0.015);
    }
}

static id eval(WKWebView *view, NSString *script) {
    __block BOOL done = NO;
    __block id value;
    __block NSError *failure;
    [view evaluateJavaScript:script completionHandler:^(id result, NSError *error) {
        value = result;
        failure = error;
        done = YES;
    }];
    waitFor(script, ^BOOL{ return done; });
    if (failure) fail([NSString stringWithFormat:@"%@: %@", script, failure]);
    return value;
}

static NSString *origin;

static void serve(int client) {
    char request[2048] = {0};
    size_t used = 0;
    while (!strstr(request, "\r\n") && used < sizeof(request) - 1) {
        ssize_t count = read(client, request + used, sizeof(request) - used - 1);
        if (count <= 0) return;
        used += count;
    }
    const char *body = "<title>External links</title>";
    dprintf(client, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %zu\r\nConnection: close\r\n\r\n%s", strlen(body), body);
}

static void startServer(void) {
    int server = socket(AF_INET, SOCK_STREAM, 0);
    check(server >= 0, @"socket");
    struct sockaddr_in address = { .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    check(bind(server, (struct sockaddr *)&address, sizeof(address)) == 0, @"bind");
    socklen_t size = sizeof(address);
    check(getsockname(server, (struct sockaddr *)&address, &size) == 0, @"getsockname");
    check(listen(server, 16) == 0, @"listen");
    origin = [NSString stringWithFormat:@"http://127.0.0.1:%u", ntohs(address.sin_port)];
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    dispatch_async(queue, ^{
        int client;
        while ((client = accept(server, NULL, NULL)) >= 0) {
            int on = 1;
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
            dispatch_async(queue, ^{ serve(client); close(client); });
        }
    });
}

/* The host's list, set the way the runtime sets it, against each URL. */
static void checkList(NativeSdkAppKitHost *host, NSArray<NSString *> *external, NSDictionary<NSString *, NSNumber *> *cases) {
    [host setAllowedNavigationOrigins:@[origin] externalURLs:external externalAction:1];
    for (NSString *text in cases) {
        NSURL *url = [NSURL URLWithString:text];
        check(url != nil, [@"a URL: " stringByAppendingString:text]);
        const BOOL allowed = NativeSdkExternalURLListMatches(host.allowedExternalURLs, url);
        check(allowed == cases[text].boolValue, [NSString stringWithFormat:@"external_links %@ %@ %@",
            [external componentsJoinedByString:@" "], cases[text].boolValue ? @"should allow" : @"should not allow", text]);
    }
}

static NSMutableArray<NSString *> *opened;
static NSMutableArray<NSString *> *asked;
static NSUInteger navigations;
static NSMutableString *notesExpected;

static NSString *notes(void) {
    fflush(stderr);
    return [NSString stringWithContentsOfFile:notesPath encoding:NSUTF8StringEncoding error:NULL] ?: @"<missing>";
}

static NSString *policyNote(NSString *shown) {
    return [NSString stringWithFormat:@"native-sdk: blocked a new window for %@: security.navigation.external_links does not allow it\n", shown];
}

/* Run one request, then check what the host was asked, what it opened and
 * noted, and that the view stayed. */
static void request(WKWebView *view, NSString *name, NSString *script, NSString *url, BOOL opens, NSString *note) {
    [opened removeAllObjects];
    [asked removeAllObjects];
    navigations = 0;
    eval(view, script);
    waitFor([name stringByAppendingString:@": the host's policy"], ^BOOL{ return asked.count > 0; });
    if (opens) waitFor([name stringByAppendingString:@": the system"], ^BOOL{ return opened.count > 0; });
    spin(0.3);
    check([asked isEqual:@[url]], [NSString stringWithFormat:@"%@: the host was asked about %@", name, asked]);
    check(opens ? [opened isEqual:@[url]] : opened.count == 0, [NSString stringWithFormat:@"%@: opened %@", name, opened]);
    check(navigations == 0, [name stringByAppendingString:@": no navigation is reported"]);
    check([view.URL.path isEqual:@"/page"] && view.window.isVisible, [name stringByAppendingString:@": the view stays on its page"]);
    [notesExpected appendString:note ?: @""];
    NSString *actual = notes();
    if (![actual isEqual:notesExpected]) fail([NSString stringWithFormat:@"%@: notes\n%@expected\n%@", name, actual, notesExpected]);
}

int main(void) {
    @autoreleasepool {
        opened = [NSMutableArray array];
        asked = [NSMutableArray array];
        notesExpected = [NSMutableString string];
        startServer();
        method_setImplementation(class_getInstanceMethod(NSWorkspace.class, @selector(openURL:)),
            imp_implementationWithBlock(^BOOL(NSWorkspace *workspace, NSURL *url) {
                [opened addObject:url.absoluteString];
                return YES;
            }));
        IMP decide = method_getImplementation(class_getInstanceMethod(NativeSdkAppKitHost.class, @selector(openExternalURLIfAllowed:)));
        method_setImplementation(class_getInstanceMethod(NativeSdkAppKitHost.class, @selector(openExternalURLIfAllowed:)),
            imp_implementationWithBlock(^BOOL(NativeSdkAppKitHost *host, NSURL *url) {
                [asked addObject:url.absoluteString ?: @""];
                return ((BOOL (*)(id, SEL, NSURL *))decide)(host, @selector(openExternalURLIfAllowed:), url);
            }));
        IMP report = method_getImplementation(class_getInstanceMethod(NativeSdkAppKitHost.class, @selector(emitNavigationForWebView:url:)));
        method_setImplementation(class_getInstanceMethod(NativeSdkAppKitHost.class, @selector(emitNavigationForWebView:url:)),
            imp_implementationWithBlock(^(NativeSdkAppKitHost *host, WKWebView *webView, NSURL *url) {
                navigations += 1;
                ((void (*)(id, SEL, WKWebView *, NSURL *))report)(host, @selector(emitNavigationForWebView:url:), webView, url);
            }));

        native_sdk_appkit_host_t *handle = native_sdk_appkit_create(
            "external-links", 14, "External links", 14, "", 0, "", 0, 1, 0, 1,
            "External links", 14, "dev.native.external-links", 25, "", 0, "main", 4,
            0, 0, 640, 480, 0, 0, 0, 1, 0, 0, 0);
        NativeSdkAppKitHost *host = CFBridgingRelease(handle);

        checkList(host, @[@"*", @"mailto:*", @"zoommtg://zoom.us"], @{
            @"http://example.com/": @YES,
            @"https://example.com/docs?q=1": @YES,
            @"zoommtg://zoom.us/join?confno=1": @NO,
            @"zoommtg://zoom.us": @YES,
            @"smb://server/share": @NO,
            @"ms-settings:privacy": @NO,
            @"mailto:someone@example.com": @YES,
            @"tel:+15550100": @NO,
            @"file:///etc/passwd": @NO,
            @"javascript:alert(1)": @NO,
            @"data:text/plain,x": @NO,
            @"blob:https://own.example/0b7c6e4e": @NO,
            @"about:blank": @NO,
            @"zero://app/index.html": @NO,
        });
        checkList(host, @[@"https://exact.example", @"zoommtg://zoom.us"], @{
            @"https://exact.example": @YES,
            @"https://exact.example/page": @YES,
            @"https://other.example/": @NO,
            @"zoommtg://zoom.us": @YES,
            @"zoommtg://zoom.us/join": @NO,
        });

        [host focusWindowWithId:1];
        [host setAllowedNavigationOrigins:@[origin] externalURLs:@[@"*", @"mailto:*"] externalAction:1];
        WKWebView *view = [host ensureMainWebViewForWindowId:1];
        [view loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:[origin stringByAppendingString:@"/page"]]]];
        waitFor(@"the page", ^BOOL{ return [view.title isEqual:@"External links"] && !view.loading; });

        notesPath = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        fflush(stderr);
        consoleFd = dup(STDERR_FILENO);
        int notesFd = open(notesPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0600);
        check(consoleFd >= 0 && notesFd >= 0 && dup2(notesFd, STDERR_FILENO) >= 0, @"capture stderr");
        close(notesFd);

        request(view, @"a page navigation to a custom scheme", @"location.href='zoommtg://zoom.us/join?confno=1';1",
            @"zoommtg://zoom.us/join?confno=1", NO, nil);
        request(view, @"a page navigation to an http(s) URL", @"location.href='https://other.example/docs';1",
            @"https://other.example/docs", YES, nil);
        request(view, @"a page navigation to the mailto: URL the policy names", @"location.href='mailto:someone@example.com';1",
            @"mailto:someone@example.com", YES, nil);
        request(view, @"window.open of a custom scheme", @"window.open('smb://server/share')===null",
            @"smb://server/share", NO, policyNote(@"smb://server"));
        request(view, @"window.open of the mailto: URL the policy names", @"window.open('mailto:someone@example.com')===null",
            @"mailto:someone@example.com", YES, nil);
        request(view, @"window.open of an http(s) URL", @"window.open('https://other.example/opened')===null",
            @"https://other.example/opened", YES, nil);
        check([NSApp.windows filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"visible == YES"]].count == 1, @"no other window opened");

        fflush(stderr);
        dup2(consoleFd, STDERR_FILENO);
        close(consoleFd);
        consoleFd = -1;
        unlink(notesPath.fileSystemRepresentation);
        [host closeWindowWithId:1];
        [host stop];
    }
    puts("PASS: macOS WebView external links");
    return 0;
}
