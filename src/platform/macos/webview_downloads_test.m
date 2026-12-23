/* Download real responses from an ephemeral loopback origin through WKWebView. */
#import "appkit_host.m"
#import <objc/runtime.h>
#include <arpa/inet.h>
#include <assert.h>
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

static void waitFor(NSString *what, BOOL (^ready)(void)) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:15];
    while (!ready()) {
        if (deadline.timeIntervalSinceNow <= 0) {
            NSLog(@"Timed out waiting for %@", what);
            abort();
        }
        @autoreleasepool {
            NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny
                untilDate:[NSDate dateWithTimeIntervalSinceNow:0.015] inMode:NSDefaultRunLoopMode dequeue:YES];
            if (event) [NSApp sendEvent:event];
        }
    }
}

static NativeSdkAppKitHost *makeHost(void) {
    native_sdk_appkit_host_t *handle = native_sdk_appkit_create(
        "downloads", 9, "Downloads", 9, "", 0, "", 0, 1, 0, 1,
        "Downloads", 9, "dev.native.downloads", 20, "", 0, "main", 4,
        0, 0, 640, 480, 0, 0, 0, 1, 0, 0, 0);
    NativeSdkAppKitHost *host = CFBridgingRelease(handle);
    host.context = (__bridge void *)host;
    [host focusWindowWithId:1];
    return host;
}

static id eval(WKWebView *view, NSString *script) {
    __block BOOL done = NO;
    __block id value;
    [view evaluateJavaScript:script completionHandler:^(id result, NSError *error) {
        if (error) NSLog(@"%@ in %@: %@", script, view.URL, error);
        assert(!error);
        value = result;
        done = YES;
    }];
    waitFor(script, ^BOOL{ return done; });
    return value;
}

static NSString *origin;
static NSURL *folder;
static dispatch_semaphore_t breakConnection;
static atomic_int noContentRequests, blockedRequests;
static NSMutableArray<NSArray *> *events;
static void (^onStarted)(void);

static void serve(int client) {
    char request[2048] = {0};
    size_t used = 0;
    while (!strstr(request, "\r\n") && used < sizeof(request) - 1) {
        ssize_t count = read(client, request + used, sizeof(request) - used - 1);
        if (count <= 0) return;
        used += count;
    }
    const char *status = "200 OK", *type = "text/plain", *disposition = "";
    const char *body = "saved bytes";
    BOOL partial = NO, stall = NO;
    if (strstr(request, "GET /page ")) {
        type = "text/html";
        body = "<title>Downloads</title><script>function link(url,name){"
               "const a=document.createElement('a');a.href=url;if(name)a.download=name;a.click()}"
               "</script>";
    } else if (strstr(request, "GET /empty ")) {
        atomic_fetch_add(&noContentRequests, 1);
        status = "204 No Content";
        type = "application/octet-stream";
        body = "";
    } else if (strstr(request, "GET /binary ")) {
        type = "application/x-native-fixture";
    } else if (strstr(request, "GET /blocked ")) {
        atomic_fetch_add(&blockedRequests, 1);
    } else {
        disposition = "Content-Disposition: AtTaChMeNt; filename=report.txt\r\n";
        partial = strstr(request, "GET /partial ") != NULL;
        stall = strstr(request, "GET /stall ") != NULL;
    }
    char chunk[4097];
    if (partial || stall) {
        memset(chunk, 'x', sizeof(chunk) - 1);
        chunk[sizeof(chunk) - 1] = 0;
        body = chunk;
    }
    dprintf(client, "HTTP/1.1 %s\r\nContent-Type: %s\r\n%sContent-Length: %zu\r\nConnection: close\r\n\r\n%s",
            status, type, disposition, strlen(body) + (partial || stall ? 1000 : 0), body);
    if (partial) dispatch_semaphore_wait(breakConnection, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
    if (stall) {
        // Keep the response open until WebKit cancels its connection.
        struct timeval timeout = { .tv_sec = 30 };
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
        char buffer[256];
        while (read(client, buffer, sizeof(buffer)) > 0) {}
    }
}

static void startServer(void) {
    int server = socket(AF_INET, SOCK_STREAM, 0);
    assert(server >= 0);
    struct sockaddr_in address = { .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    assert(bind(server, (struct sockaddr *)&address, sizeof(address)) == 0);
    socklen_t size = sizeof(address);
    assert(getsockname(server, (struct sockaddr *)&address, &size) == 0);
    assert(listen(server, 16) == 0);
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

static WKWebView *loadView(NativeSdkAppKitHost *host, NSString *label) {
    [host setAllowedNavigationOrigins:@[origin] externalURLs:@[] externalAction:0];
    NSString *page = [origin stringByAppendingString:@"/page"];
    WKWebView *view;
    if ([label isEqual:@"main"]) {
        view = [host ensureMainWebViewForWindowId:1];
        [view loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:page]]];
    } else {
        assert([host createWebViewInWindow:1 label:label url:page x:0 y:0 width:420 height:280
                                    layer:1 transparent:NO bridgeEnabled:NO windowDragRegions:NO]);
        view = [host existingWebViewInWindow:1 label:label];
    }
    waitFor(@"HTTP fixture", ^BOOL{ return [view.title isEqual:@"Downloads"] && !view.loading; });
    return view;
}

static void receive(void *context, const native_sdk_appkit_event_t *event) {
    if (event->kind != NATIVE_SDK_APPKIT_EVENT_WEBVIEW_DOWNLOAD) return;
    NativeSdkAppKitHost *host = (__bridge NativeSdkAppKitHost *)context;
    assert(!host.didShutdown);
    // The session recorder commits on return from the application handler.
    if (event->download_state == NativeSdkDownloadStarted && onStarted) onStarted();
    assert(event->window_id == 1);
    [events addObject:@[@(event->download_id), @(event->download_state),
                        @(event->view_label), @(event->download_url), @(event->download_path)]];
}

static void setPolicies(NativeSdkAppKitHost *host, int download, int camera, int mic) {
    native_sdk_appkit_set_webview_policies((__bridge native_sdk_appkit_host_t *)host, download, camera, mic, 0, 0, 0);
}

static void checkPermissions(NativeSdkAppKitHost *host, WKWebView *view) API_AVAILABLE(macos(12.0)) {
    WKPermissionDecision decisions[] = { WKPermissionDecisionPrompt, WKPermissionDecisionGrant, WKPermissionDecisionDeny };
    int combined[3][3] = {{0, 0, 2}, {0, 1, 2}, {2, 2, 2}};
    for (int camera = 0; camera < 3; camera++) {
        for (int mic = 0; mic < 3; mic++) {
            setPolicies(host, 1, camera, mic);
            for (NSNumber *kind in @[@(WKMediaCaptureTypeCamera), @(WKMediaCaptureTypeMicrophone), @(WKMediaCaptureTypeCameraAndMicrophone)]) {
                WKMediaCaptureType type = kind.integerValue;
                int expected = type == WKMediaCaptureTypeCamera ? camera : type == WKMediaCaptureTypeMicrophone ? mic : combined[camera][mic];
                __block int calls = 0;
                WKPermissionDecision decision = decisions[expected];
                [view.UIDelegate webView:view requestMediaCapturePermissionForOrigin:nil initiatedByFrame:nil type:type
                         decisionHandler:^(WKPermissionDecision actual) { assert(actual == decision); calls++; }];
                assert(calls == 1);
            }
        }
    }
}

// Drain the callbacks for this download. Keeping all its steps here also
// catches a second terminal callback leaking into the next download.
static void expect(uint64_t identifier, NSString *label, NSString *url, NSURL *file, NativeSdkDownloadState final) {
    NSUInteger count = file ? 2 : 1;
    waitFor([NSString stringWithFormat:@"download %llu of %@", identifier, url], ^BOOL{ return events.count >= count; });
    assert(events.count == count);
    NSString *path = file.path ?: @"";
    for (NSUInteger i = 0; i < count; i++) {
        NSArray *expected = @[@(identifier), @(i + 1 < count ? NativeSdkDownloadStarted : final), label, url, path];
        if (![events[i] isEqual:expected]) NSLog(@"event %@ expected %@", events[i], expected);
        assert([events[i] isEqual:expected]);
    }
    [events removeAllObjects];
}

static void assertBytes(NSURL *file, NSString *expected) {
    NSString *bytes = [NSString stringWithContentsOfURL:file encoding:NSUTF8StringEncoding error:NULL];
    assert([bytes isEqual:expected]);
}

static NSSavePanel *waitForPanel(WKWebView *view) {
    NativeSdkPageUI *ui = (id)view.UIDelegate;
    waitFor([NSString stringWithFormat:@"download save sheet (%@, id %llu)", view.URL, ui.host.lastDownloadId], ^BOOL{
        return ui.dialogs.anyObject.panel && ui.dialogs.anyObject.panel == view.window.attachedSheet;
    });
    return ui.dialogs.anyObject.panel;
}

// AppKit publishes the selected URL only after the user has confirmed the
// save panel (and its overwrite alert). Supply that one result to the real
// page-dialog completion, then dismiss the actual sheet.
@interface SelectedFile : NSObject
@property(nonatomic, strong) NSURL *URL;
@end
@implementation SelectedFile
@end

static void choose(WKWebView *view, NSString *name, void (^afterReply)(void)) {
    NSSavePanel *panel = waitForPanel(view);
    NativeSdkPageUI *ui = (id)view.UIDelegate;
    NativeSdkDialog *dialog = ui.dialogs.anyObject;
    SelectedFile *selection = [[SelectedFile alloc] init];
    selection.URL = [folder URLByAppendingPathComponent:name];
    dialog.panel = (id)selection;
    [ui finishDialog:dialog response:NSModalResponseOK];
    assert(events.count == 0);
    dialog.panel = panel;
    NSWindow *parent = panel.sheetParent;
    if (afterReply) afterReply();
    if (panel.sheetParent) [parent endSheet:panel returnCode:NSModalResponseCancel];
    waitFor(@"sheet dismissal", ^BOOL{ return view.window.attachedSheet != panel; });
}

static void checkDownloads(NativeSdkAppKitHost *host, WKWebView *view) API_AVAILABLE(macos(11.3)) {
    setPolicies(host, 1, 0, 0);
    NSString *attachment = [origin stringByAppendingString:@"/attachment"];
    for (NSUInteger i = 0; i < 2; i++) {
        eval(view, @"link('/attachment')");
        NSURL *file = [folder URLByAppendingPathComponent:i == 0 ? @"report.txt" : @"report (1).txt"];
        expect(i + 1, @"main", attachment, file, NativeSdkDownloadCompleted);
        assertBytes(file, @"saved bytes");
    }
    eval(view, @"link('/binary')");
    waitFor(@"binary destination", ^BOOL{ return events.count > 0; });
    NSURL *binary = [NSURL fileURLWithPath:events[0][4]];
    assert([binary.URLByDeletingLastPathComponent.path isEqual:folder.path]);
    expect(3, @"main", [origin stringByAppendingString:@"/binary"], binary, NativeSdkDownloadCompleted);
    assertBytes(binary, @"saved bytes");

    NSString *blob = eval(view, @"const blob=URL.createObjectURL(new Blob(['blob bytes']));link(blob,'blob.txt');blob");
    NSURL *blobFile = [folder URLByAppendingPathComponent:@"blob.txt"];
    expect(4, @"main", blob, blobFile, NativeSdkDownloadCompleted);
    assertBytes(blobFile, @"blob bytes");
    eval(view, @"link('data:text/plain,inline','data.txt')");
    NSURL *dataFile = [folder URLByAppendingPathComponent:@"data.txt"];
    expect(5, @"main", @"data:text/plain", dataFile, NativeSdkDownloadCompleted);
    assertBytes(dataFile, @"inline");

    setPolicies(host, 2, 0, 0);
    eval(view, @"link('/attachment')");
    expect(6, @"main", attachment, nil, NativeSdkDownloadCancelled);
    eval(view, @"link(location.origin.replace('127.0.0.1','localhost')+'/blocked','blocked.txt')");
    eval(view, @"link('/empty')");
    waitFor(@"204 navigation to finish", ^BOOL{ return atomic_load(&noContentRequests) == 1 && !view.loading; });
    assert([eval(view, @"document.title") isEqual:@"Downloads"] && [view.URL.path isEqual:@"/page"]);
    assert(host.lastDownloadId == 6 && events.count == 0);

    setPolicies(host, 0, 0, 0);
    eval(view, @"link('/attachment')");
    NSSavePanel *panel = waitForPanel(view);
    NativeSdkPageUI *ui = (id)view.UIDelegate;
    NativeSdkDialog *dialog = ui.dialogs.anyObject;
    void (^reply)(NSModalResponse) = dialog.pageReply;
    dialog.pageReply = ^(NSModalResponse response) {
        reply(response);
        assert(events.count == 0);
    };
    [panel cancel:nil];
    expect(7, @"main", attachment, nil, NativeSdkDownloadCancelled);
    assert(atomic_load(&blockedRequests) == 0);

    NSURL *chosen = [folder URLByAppendingPathComponent:@"chosen.txt"];
    for (NSUInteger i = 0; i < 2; i++) {
        if (i) assert([@"old bytes" writeToURL:chosen atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
        eval(view, @"link('/attachment')");
        choose(view, chosen.lastPathComponent, nil);
        expect(8 + i, @"main", attachment, chosen, NativeSdkDownloadCompleted);
        assertBytes(chosen, @"saved bytes");
    }
    eval(view, @"link('/partial')");
    choose(view, chosen.lastPathComponent, nil);
    dispatch_semaphore_signal(breakConnection);
    expect(10, @"main", [origin stringByAppendingString:@"/partial"], chosen, NativeSdkDownloadFailed);
    assertBytes(chosen, @"saved bytes");
}

static void checkChildPolicy(NativeSdkAppKitHost *host, WKWebView *main) API_AVAILABLE(macos(11.3)) {
    const char *origins[] = { "*" };
    const native_sdk_webview_policy_t policy = { "browser", origins, 1, {0, 2, 0, 0, 0} };
    native_sdk_appkit_host_t *handle = (__bridge native_sdk_appkit_host_t *)host;
    native_sdk_appkit_set_webview_security(handle, &policy, 1);
    setPolicies(host, 1, 1, 1);
    [host setAllowedNavigationOrigins:@[@"zero://app"] externalURLs:@[] externalAction:0];
    assert([host createWebViewInWindow:1 label:@"browser" url:[origin stringByAppendingString:@"/page"]
            x:0 y:0 width:420 height:280 layer:1 transparent:NO bridgeEnabled:NO windowDragRegions:NO]);
    WKWebView *child = [host existingWebViewInWindow:1 label:@"browser"];
    waitFor(@"browser", ^BOOL{ return [child.title isEqual:@"Downloads"] && !child.loading; });
    if (@available(macOS 12.0, *)) {
        for (WKWebView *view in @[main, child]) {
            __block int calls = 0;
            [view.UIDelegate webView:view requestMediaCapturePermissionForOrigin:nil initiatedByFrame:nil type:WKMediaCaptureTypeCamera
                     decisionHandler:^(WKPermissionDecision answer) {
                         assert(answer == (view == main ? WKPermissionDecisionGrant : WKPermissionDecisionPrompt));
                         calls++;
                     }];
            assert(calls == 1);
        }
    }
    uint64_t identifier = host.lastDownloadId + 1;
    eval(child, @"link('/attachment')");
    NSURL *file = [folder URLByAppendingPathComponent:@"report (2).txt"];
    expect(identifier, @"browser", [origin stringByAppendingString:@"/attachment"], file, NativeSdkDownloadCompleted);
    assertBytes(file, @"saved bytes");
    assert([host closeWebViewInWindow:1 label:@"browser"]);
    native_sdk_appkit_set_webview_security(handle, NULL, 0);
    setPolicies(host, 0, 0, 0);
}

static void checkFileNavigations(NativeSdkAppKitHost *host, WKWebView *view) {
    NSURL *image = [folder URLByAppendingPathComponent:@"pixel.png"];
    NSData *png = [[NSData alloc] initWithBase64EncodedString:
        @"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR4nGNoAAAAggCBd81ytgAAAABJRU5ErkJggg==" options:0];
    assert([png writeToURL:image atomically:YES]);
    NSURL *missing = [folder URLByAppendingPathComponent:@"missing.html"];
    [host setAllowedNavigationOrigins:@[image.absoluteString, missing.absoluteString, folder.absoluteString]
                         externalURLs:@[] externalAction:0];
    [view loadFileURL:image allowingReadAccessToURL:folder];
    waitFor(@"PNG navigation", ^BOOL{ return !view.loading && [view.URL isEqual:image]; });
    assert([eval(view, @"document.contentType") isEqual:@"image/png"]);
    eval(view, @"void (window.originalImage = document.images[0])");
    for (NSURL *invalid in @[missing, folder]) {
        [view loadFileURL:invalid allowingReadAccessToURL:folder];
        waitFor(@"invalid file navigation", ^BOOL{ return !view.loading; });
        assert([view.URL isEqual:image]);
        assert([eval(view, @"window.originalImage === document.images[0] && originalImage.naturalWidth === 1") boolValue]);
    }
    assert(events.count == 0);
}

static void checkCloseFromStarted(NativeSdkAppKitHost *host) API_AVAILABLE(macos(11.3)) {
    WKWebView *view = loadView(host, @"child");
    NSURL *chosen = [folder URLByAppendingPathComponent:@"interrupted.txt"];
    uint64_t identifier = host.lastDownloadId + 1;
    onStarted = ^{ assert(native_sdk_appkit_close_webview((__bridge native_sdk_appkit_host_t *)host, 1, "child", 5)); };
    eval(view, @"link('/stall')");
    choose(view, chosen.lastPathComponent, nil);
    expect(identifier, @"child", [origin stringByAppendingString:@"/stall"], chosen, NativeSdkDownloadCancelled);
    onStarted = nil;
    assert(host.downloads.count == 0 && ![NSFileManager.defaultManager fileExistsAtPath:chosen.path]);
}

static void checkPendingSave(BOOL quit) API_AVAILABLE(macos(11.3)) {
    NativeSdkAppKitHost *host = makeHost();
    host.callback = receive;
    native_sdk_appkit_host_t *handle = (__bridge native_sdk_appkit_host_t *)host;
    WKWebView *view = loadView(host, @"child");
    setPolicies(host, 0, 0, 0);
    NSURL *chosen = [folder URLByAppendingPathComponent:quit ? @"quit.txt" : @"closed.txt"];
    eval(view, @"link('/attachment')");
    waitForPanel(view);
    if (quit) {
        // Run the same queue ordering as quitApp in a running app: the save
        // reply is queued first, then quit requests shutdown on the next turn.
        NativeSdkNextModalTurn(^{
            choose(view, chosen.lastPathComponent, ^{
                assert(NSApp.running);
                native_sdk_appkit_request_stop(handle);
                assert(host.stopRequested && !host.didShutdown);
            });
        });
        [NSApp run];
        assert(host.didShutdown);
    } else {
        choose(view, chosen.lastPathComponent, ^{
            assert(native_sdk_appkit_close_webview(handle, 1, "child", 5));
        });
    }
    // Drain past the queued save reply even when closing the view dismissed
    // its sheet synchronously.
    __block BOOL drained = NO;
    dispatch_async(dispatch_get_main_queue(), ^{ drained = YES; });
    waitFor(@"queued save reply", ^BOOL{ return drained; });
    assert(events.count == 0);
    assert(host.downloads.count == 0 && ![NSFileManager.defaultManager fileExistsAtPath:chosen.path]);
    [host closeWindowWithId:1];
    [host stop];
}

static void checkTeardown(NSString *action, BOOL waitingForPanel) API_AVAILABLE(macos(11.3)) {
    NativeSdkAppKitHost *host = makeHost();
    host.callback = receive;
    NSString *label = [action isEqual:@"child"] ? @"child" : @"main";
    WKWebView *view = loadView(host, label);
    setPolicies(host, waitingForPanel ? 0 : 1, 0, 0);
    eval(view, @"link('/stall')");
    NSURL *file = nil;
    if (waitingForPanel) waitForPanel(view);
    else {
        waitFor(@"in-flight download", ^BOOL{ return events.count > 0; });
        file = [NSURL fileURLWithPath:events[0][4]];
    }
    NSWindow *window = view.window;
    if ([action isEqual:@"child"]) assert([host closeWebViewInWindow:1 label:label]);
    else if ([action isEqual:@"window"]) [host closeWindowWithId:1];
    else if ([action isEqual:@"stop"]) [host stop];
    else {
        native_sdk_appkit_stop((__bridge native_sdk_appkit_host_t *)host);
        waitFor(@"shutdown", ^BOOL{ return host.didShutdown; });
        assert(events.count == (waitingForPanel ? 0 : 1));
        [events removeAllObjects];
    }
    if (![action isEqual:@"shutdown"]) {
        expect(1, label, [origin stringByAppendingString:@"/stall"], file, NativeSdkDownloadCancelled);
    }
    assert(!window.attachedSheet && host.downloads.count == 0);
    if (host.windows[@1]) [host closeWindowWithId:1];
    [host stop];
}

int main(void) {
    @autoreleasepool {
        if (@available(macOS 11.3, *)) {
            breakConnection = dispatch_semaphore_create(0);
            startServer();
            events = [NSMutableArray array];
            folder = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
                      URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
            assert([NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:NO attributes:nil error:NULL]);
            // Keep CI downloads and collision tests in a private directory.
            method_setImplementation(class_getInstanceMethod(NativeSdkDownload.class, @selector(downloadsDirectory)),
                                     imp_implementationWithBlock(^NSURL *(NativeSdkDownload *entry) { return folder; }));
            NativeSdkAppKitHost *host = makeHost();
            host.callback = receive;
            WKWebView *view = loadView(host, @"main");
            if (@available(macOS 12.0, *)) checkPermissions(host, view);
            checkDownloads(host, view);
            checkChildPolicy(host, view);
            checkCloseFromStarted(host);
            checkFileNavigations(host, view);
            [host closeWindowWithId:1];
            [host stop];
            checkPendingSave(NO);
            checkPendingSave(YES);
            for (NSString *action in @[@"child", @"window", @"stop", @"shutdown"]) {
                checkTeardown(action, YES);
                checkTeardown(action, NO);
            }
            assert(events.count == 0);
            assert([NSFileManager.defaultManager removeItemAtURL:folder error:NULL]);
        }
    }
    return 0;
}
