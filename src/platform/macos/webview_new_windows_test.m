/* New-window requests in system WebViews: target=_blank links and
 * window.open on a page served from an ephemeral loopback origin. The view
 * opens no window and reports no navigation; an external URL that
 * external_links allows goes to the system browser once (NSWorkspace's
 * openURL: is replaced, so no browser starts); the app's own pages,
 * about:blank and other external URLs open nothing, and the host notes each
 * on stderr, which is captured into a file and checked line by line.
 * evaluateJavaScript runs as a user gesture, so WebKit's popup blocking
 * lets every request through. */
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
    const char *body = strstr(request, "GET /page ")
        ? "<title>New windows</title><script>function go(href){const a=document.createElement('a');"
          "a.href=href;a.target='_blank';document.body.appendChild(a);a.click();a.remove()}</script>"
        : "<title>Other page</title>";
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

static NSMutableArray<NSString *> *opened;
static NSUInteger navigations;
static NSMutableString *notesExpected;

static NSString *notes(void) {
    fflush(stderr);
    return [NSString stringWithContentsOfFile:notesPath encoding:NSUTF8StringEncoding error:NULL] ?: @"<missing>";
}

static NSString *ownNote(NSString *shown) {
    return [NSString stringWithFormat:@"native-sdk: blocked a new window for %@: WebViews open no windows of their own; open app windows through the window API\n", shown];
}

static NSString *policyNote(NSString *shown) {
    return [NSString stringWithFormat:@"native-sdk: blocked a new window for %@: security.navigation.external_links does not allow it\n", shown];
}

static void checkChildNavigation(WKWebView *child, NSString *target) {
    // WKWebView can publish the URL and clear loading before it publishes
    // the new title. Wait for all three on the original view. A system
    // open is already a failure, even if the navigation never completes.
    BOOL (^loaded)(void) = ^BOOL{
        return !child.loading && [child.URL.absoluteString isEqual:target] && [child.title isEqual:@"Other page"];
    };
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:15];
    while (!loaded() && !opened.count && deadline.timeIntervalSinceNow > 0) spin(0.015);
    NSString *state = [NSString stringWithFormat:@"child navigation: URL=%@ loading=%d title=\"%@\"\n"
        @"child navigation: system opens=%zu URLs=[%@]", child.URL, child.loading, child.title,
        opened.count, [opened componentsJoinedByString:@", "]];
    dprintf(loaded() && !opened.count ? STDOUT_FILENO : consoleFd, "%s\n", state.UTF8String);
    check(opened.count == 0, @"child link must not open a system browser");
    check(loaded(), @"child loaded the other site in place");
}

/* Run one request, then check what it opened, noted and navigated. */
static void request(WKWebView *view, NSString *name, NSString *script, id result, NSString *sent, NSString *note) {
    [opened removeAllObjects];
    navigations = 0;
    id value = eval(view, script);
    if (result) check([value isEqual:result], [NSString stringWithFormat:@"%@: the script's answer %@", name, value]);
    if (sent) waitFor([name stringByAppendingString:@": the system browser"], ^BOOL{ return opened.count > 0; });
    spin(0.3);
    check(sent ? [opened isEqual:@[sent]] : opened.count == 0, [NSString stringWithFormat:@"%@: opened %@", name, opened]);
    check(navigations == 0, [name stringByAppendingString:@": no navigation is reported"]);
    check([view.URL.path isEqual:@"/page"] && view.window.isVisible, [name stringByAppendingString:@": the view stays on its page"]);
    [notesExpected appendString:note ?: @""];
    NSString *actual = notes();
    if (![actual isEqual:notesExpected]) fail([NSString stringWithFormat:@"%@: notes\n%@expected\n%@", name, actual, notesExpected]);
}

int main(void) {
    @autoreleasepool {
        opened = [NSMutableArray array];
        notesExpected = [NSMutableString string];
        startServer();
        method_setImplementation(class_getInstanceMethod(NSWorkspace.class, @selector(openURL:)),
            imp_implementationWithBlock(^BOOL(NSWorkspace *workspace, NSURL *url) {
                [opened addObject:url.absoluteString];
                return YES;
            }));
        IMP report = method_getImplementation(class_getInstanceMethod(NativeSdkAppKitHost.class, @selector(emitNavigationForWebView:url:)));
        method_setImplementation(class_getInstanceMethod(NativeSdkAppKitHost.class, @selector(emitNavigationForWebView:url:)),
            imp_implementationWithBlock(^(NativeSdkAppKitHost *host, WKWebView *webView, NSURL *url) {
                navigations += 1;
                ((void (*)(id, SEL, WKWebView *, NSURL *))report)(host, @selector(emitNavigationForWebView:url:), webView, url);
            }));

        native_sdk_appkit_host_t *handle = native_sdk_appkit_create(
            "new-windows", 11, "New windows", 11, "", 0, "", 0, 1, 0, 1,
            "New windows", 11, "dev.native.new-windows", 22, "", 0, "main", 4,
            0, 0, 640, 480, 0, 0, 0, 1, 0, 0, 0);
        NativeSdkAppKitHost *host = CFBridgingRelease(handle);
        [host focusWindowWithId:1];
        [host setAllowedNavigationOrigins:@[origin] externalURLs:@[@"https://allowed.example/*"] externalAction:1];
        WKWebView *view = [host ensureMainWebViewForWindowId:1];
        [view loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:[origin stringByAppendingString:@"/page"]]]];
        waitFor(@"the page", ^BOOL{ return [view.title isEqual:@"New windows"] && !view.loading; });

        notesPath = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        fflush(stderr);
        consoleFd = dup(STDERR_FILENO);
        int notesFd = open(notesPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0600);
        check(consoleFd >= 0 && notesFd >= 0 && dup2(notesFd, STDERR_FILENO) >= 0, @"capture stderr");
        close(notesFd);

        NSString *own = [origin stringByAppendingString:@"/own"];
        request(view, @"a target=_blank link to the app's own page", [NSString stringWithFormat:@"go('%@')", own], nil, nil, ownNote(origin));
        request(view, @"a target=_blank link the policy allows", @"go('https://allowed.example/docs')", nil, @"https://allowed.example/docs", nil);
        request(view, @"a target=_blank link the policy does not allow", @"go('https://other.example/')", nil, nil, policyNote(@"https://other.example"));
        request(view, @"window.open of an allowed URL", @"window.open('https://allowed.example/opened')===null", @YES, @"https://allowed.example/opened", nil);
        request(view, @"window.open of the app's own page", [NSString stringWithFormat:@"window.open('%@')===null", own], @YES, nil, ownNote(origin));
        request(view, @"window.open of a URL the policy does not allow", @"window.open('https://other.example/opened')===null", @YES, nil, policyNote(@"https://other.example"));
        request(view, @"window.open with no URL", @"window.open()===null", @YES, nil, ownNote(@"about:blank"));
        const char *origins[] = { "*" };
        const native_sdk_webview_policy_t policy = { "browser", origins, 1, {0} };
        native_sdk_appkit_set_webview_security(handle, &policy, 1);
        NSString *other = [origin stringByReplacingOccurrencesOfString:@"127.0.0.1" withString:@"localhost"];
        NSString *target = [other stringByAppendingString:@"/other"];
        [host setAllowedNavigationOrigins:@[origin] externalURLs:@[other, @"https://allowed.example/*", @"mailto:*"] externalAction:1];
        check([host createWebViewInWindow:1 label:@"browser" url:[origin stringByAppendingString:@"/page"]
              x:0 y:0 width:400 height:300 layer:1 transparent:NO bridgeEnabled:NO windowDragRegions:NO], @"create child");
        WKWebView *child = [host existingWebViewInWindow:1 label:@"browser"];
        waitFor(@"child page", ^BOOL{ return [child.title isEqual:@"New windows"] && !child.loading; });
        request(child, @"child popup stays closed", @"go('https://allowed.example/docs')", nil, nil, ownNote(@"https://allowed.example"));
        NSString *mail = @"document.body.innerHTML='<a href=mailto:test@example.org>mail</a>';document.links[0].click()";
        request(child, @"child email link", mail, nil, @"mailto:test@example.org", nil);
        [host setAllowedNavigationOrigins:@[origin] externalURLs:@[other] externalAction:1];
        request(child, @"blocked email", mail, nil, nil, nil);
        NSString *link = [NSString stringWithFormat:@"document.body.innerHTML='<a href=%@>next</a>';document.links[0].click()", target];
        request(view, @"main stays put", link, nil, target, nil);
        [opened removeAllObjects];
        eval(child, link);
        checkChildNavigation(child, target);
        check(![host navigateWebViewInWindow:1 label:@"browser" url:@"zero://app"], @"child wildcard excludes assets");
        native_sdk_appkit_set_webview_security(handle, NULL, 0);
        check([NSApp.windows filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"visible == YES"]].count == 1, @"no other window opened");

        fflush(stderr);
        dup2(consoleFd, STDERR_FILENO);
        close(consoleFd);
        consoleFd = -1;
        unlink(notesPath.fileSystemRepresentation);
        [host closeWindowWithId:1];
        [host stop];
    }
    puts("PASS: macOS WebView new-window requests");
    return 0;
}
