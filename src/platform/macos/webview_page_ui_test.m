/* Exercise page UI through real documents in the production AppKit host. */
#import "appkit_host.m"
#import <PDFKit/PDFKit.h>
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
        "page-ui", 7, "Page UI", 7, "", 0, "", 0, 1, 0, 1,
        "Page UI", 7, "dev.native.page-ui", 18, "", 0, "main", 4,
        0, 0, 640, 480, 0, 0, 0, 1, 0, 0, 0);
    NativeSdkAppKitHost *host = CFBridgingRelease(handle);
    [host focusWindowWithId:1];
    return host;
}

// A child first navigates to its creation URL. Wait for the fixture
// itself so an earlier about:blank navigation cannot satisfy the wait.
@interface PageLoaded : NSObject <WKScriptMessageHandler>
@property(nonatomic) BOOL loaded;
@end
@implementation PageLoaded
- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message {
    self.loaded = YES;
}
@end

static WKWebView *makeView(NativeSdkAppKitHost *host, NSString *label, BOOL bridge) {
    WKWebView *view;
    if ([label isEqual:@"main"]) {
        view = [host ensureMainWebViewForWindowId:1];
    } else {
        assert([host createWebViewInWindow:1 label:label url:@"about:blank" x:0 y:0 width:420 height:280
            layer:1 transparent:NO bridgeEnabled:bridge windowDragRegions:NO]);
        view = [host existingWebViewInWindow:1 label:label];
    }
    PageLoaded *ready = [[PageLoaded alloc] init];
    WKUserContentController *controller = view.configuration.userContentController;
    [controller addScriptMessageHandler:ready name:@"ready"];
    NSString *html = [NSString stringWithFormat:@"<h1>Page UI %@</h1><input id='file' type='file'>"
        "<script>onload = () => webkit.messageHandlers.ready.postMessage(true)</script>", label];
    [view loadHTMLString:html baseURL:nil];
    waitFor(@"fixture load", ^BOOL{ return ready.loaded; });
    [controller removeScriptMessageHandlerForName:@"ready"];
    return view;
}

static id eval(WKWebView *view, NSString *script) {
    __block BOOL done = NO;
    __block id value;
    [view evaluateJavaScript:script completionHandler:^(id result, NSError *error) {
        if (error) NSLog(@"%@: %@", script, error);
        assert(!error);
        value = result;
        done = YES;
    }];
    waitFor(script, ^BOOL{ return done; });
    return value;
}

// Change only the destination of WebKit's real print operation in the PDF cases.
static NSURL *pdfDestination;
static WKWebView *printedView;
static unsigned printCount;
@implementation NativeSdkWebView (PagePrintProbe)
- (NSPrintOperation *)printOperationWithPrintInfo:(NSPrintInfo *)info {
    printedView = self;
    printCount++;
    if (pdfDestination) {
        info.jobDisposition = NSPrintSaveJob;
        info.dictionary[NSPrintJobSavingURL] = pdfDestination;
    }
    NSPrintOperation *operation = [super printOperationWithPrintInfo:info];
    if (pdfDestination) operation.showsPrintPanel = operation.showsProgressPanel = NO;
    return operation;
}
@end

static void sendKey(NSWindow *window, BOOL escape) {
    NSString *key = escape ? @"\e" : @"\r";
    NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0
        timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:window.windowNumber context:nil
        characters:key charactersIgnoringModifiers:key isARepeat:NO keyCode:escape ? 53 : 36];
    if (![window performKeyEquivalent:event]) [window sendEvent:event];
}

static void checkAlerts(WKWebView *view) {
    NativeSdkPageUI *ui = (id)view.UIDelegate;
    for (NSString *kind in @[@"alert", @"confirm", @"prompt"]) {
        BOOL prompt = [kind isEqual:@"prompt"];
        BOOL alertOnly = [kind isEqual:@"alert"];
        for (unsigned action = 0; action < 4; action++) {
            BOOL cancel = action % 2 == 1;
            NSString *script = [NSString stringWithFormat:@"%@('From page'%@)", kind, prompt ? @", 'Initial'" : @""];
            __block BOOL done = NO;
            __block id value;
            [view evaluateJavaScript:script completionHandler:^(id result, NSError *error) {
                assert(!error);
                value = result;
                done = YES;
            }];
            waitFor(script, ^BOOL{ return ui.dialogs.anyObject.alert.window == view.window.attachedSheet && ui.dialogs.count > 0; });
            NSAlert *alert = ui.dialogs.anyObject.alert;
            assert([alert.messageText isEqual:@"From page"]);
            assert(alert.buttons.count == (alertOnly ? 1 : 2));
            for (NSButton *button in alert.buttons) assert(button.title.length > 0);
            if (prompt) {
                NSTextField *field = (id)alert.accessoryView;
                assert([field.stringValue isEqual:@"Initial"]);
                field.stringValue = @"Edited";
            }
            if (action < 2) sendKey(alert.window, cancel);
            else [alert.buttons[cancel && !alertOnly ? 1 : 0] performClick:nil];
            waitFor([NSString stringWithFormat:@"%@ action %u", kind, action], ^BOOL{ return done; });
            if (prompt) assert(cancel ? value == NSNull.null : [value isEqual:@"Edited"]);
            else if (!alertOnly) assert([value isEqual:@(!cancel)]);
        }
    }
}

static void checkFiles(WKWebView *view) {
    NativeSdkPageUI *ui = (id)view.UIDelegate;
    for (NSString *attribute in @[@"", @"multiple", @"webkitdirectory"]) {
        NSString *script = [NSString stringWithFormat:
            @"file.removeAttribute('multiple'); file.removeAttribute('webkitdirectory');"
             "if ('%@') file.setAttribute('%@',''); file.click()", attribute, attribute];
        eval(view, script);
        waitFor(@"file input sheet", ^BOOL{ return ui.dialogs.count && ui.dialogs.anyObject.panel == view.window.attachedSheet; });
        NSOpenPanel *panel = (id)ui.dialogs.anyObject.panel;
        BOOL directories = [attribute isEqual:@"webkitdirectory"];
        assert(panel.canChooseDirectories == directories && panel.canChooseFiles != directories);
        assert(panel.allowsMultipleSelection == [attribute isEqual:@"multiple"]);
        [panel cancel:nil];
        waitFor(@"file input cancellation", ^BOOL{ return ui.dialogs.count == 0; });
        assert([eval(view, @"file.files.length") isEqual:@0]);
    }
}

static void checkPrint(WKWebView *view, NSString *label) {
    NativeSdkPageUI *ui = (id)view.UIDelegate;
    unsigned before = printCount;
    pdfDestination = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"pdf"]]];
    eval(view, @"print()");
    waitFor(@"PDF", ^BOOL{ return printCount > before && ui.printOperation == nil; });
    assert(printedView == view && printCount == before + 1);
    PDFDocument *pdf = [[PDFDocument alloc] initWithURL:pdfDestination];
    assert(pdf.pageCount >= 1 && [pdf.string containsString:[@"Page UI " stringByAppendingString:label]]);
    assert([NSFileManager.defaultManager removeItemAtURL:pdfDestination error:nil]);
    pdfDestination = nil;
    eval(view, @"print(); print()");
    waitFor(@"print sheet", ^BOOL{ return view.window.attachedSheet != nil; });
    assert(ui.printOperation && printCount == before + 2);
    [view.window endSheet:view.window.attachedSheet returnCode:NSModalResponseCancel];
    waitFor(@"print cancellation", ^BOOL{ return ui.printOperation == nil; });
    assert(printCount == before + 2);
}

static void checkFallback(NativeSdkAppKitHost *host, WKWebView *view, BOOL hidden) {
    NSWindow *parent = view.window;
    NSWindow *otherSheet = [[NSWindow alloc] init];
    if (hidden) [parent orderOut:nil];
    else [parent beginSheet:otherSheet completionHandler:nil];
    NativeSdkPageUI *ui = (id)view.UIDelegate;
    __block BOOL seen = NO;
    NSTimer *timer = [NSTimer timerWithTimeInterval:0.02 repeats:YES block:^(NSTimer *t) {
        NSAlert *alert = ui.dialogs.anyObject.alert;
        if (!alert || NSApp.modalWindow != alert.window) return;
        assert(alert.window.sheetParent == nil);
        seen = YES;
        [t invalidate];
        [alert.buttons.firstObject performClick:nil];
    }];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSModalPanelRunLoopMode];
    eval(view, @"alert('Fallback')");
    assert(seen);
    if (hidden) [host focusWindowWithId:1];
    else {
        assert(parent.attachedSheet == otherSheet);
        [parent endSheet:otherSheet];
    }
}

// Observe the actual replies to WebKit, even if the document that asked
// for the dialog no longer exists by the time AppKit returns.
@interface TeardownPageUI : NativeSdkPageUI
@property(nonatomic) NSUInteger replies;
@end

@implementation TeardownPageUI
- (void)webView:(WKWebView *)view runJavaScriptAlertPanelWithMessage:(NSString *)message
    initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(void))reply {
    [super webView:view runJavaScriptAlertPanelWithMessage:message initiatedByFrame:frame completionHandler:^{
        self.replies++;
        reply();
    }];
}

- (void)webView:(WKWebView *)view runJavaScriptConfirmPanelWithMessage:(NSString *)message
    initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(BOOL))reply {
    [super webView:view runJavaScriptConfirmPanelWithMessage:message initiatedByFrame:frame completionHandler:^(BOOL ok) {
        assert(!ok);
        self.replies++;
        reply(ok);
    }];
}

- (void)webView:(WKWebView *)view runJavaScriptTextInputPanelWithPrompt:(NSString *)message
    defaultText:(NSString *)text initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(NSString *))reply {
    [super webView:view runJavaScriptTextInputPanelWithPrompt:message defaultText:text initiatedByFrame:frame
        completionHandler:^(NSString *value) {
            assert(!value);
            self.replies++;
            reply(value);
        }];
}

- (void)webView:(WKWebView *)view runOpenPanelWithParameters:(WKOpenPanelParameters *)params
    initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(NSArray<NSURL *> *))reply {
    [super webView:view runOpenPanelWithParameters:params initiatedByFrame:frame completionHandler:^(NSArray<NSURL *> *urls) {
        assert(!urls);
        self.replies++;
        reply(urls);
    }];
}
@end

static void checkTeardown(NSString *kind, NSString *action) {
    NSLog(@"Teardown %@ during %@", kind, action);
    NativeSdkAppKitHost *host = makeHost();
    WKWebView *view = makeView(host, @"child", NO);
    NSWindow *window = view.window;
    NativeSdkPageUI *ui = (id)view.UIDelegate;
    TeardownPageUI *observer = [[TeardownPageUI alloc] init];
    BOOL print = [kind isEqual:@"print"];
    if (!print) {
        observer.host = host;
        observer.dialogs = [NSMutableSet set];
        view.UIDelegate = ui = observer;
    }
    NSString *script = [kind isEqual:@"file"] ? @"file.click()" : [NSString stringWithFormat:@"%@('Close')", kind];
    [view evaluateJavaScript:script completionHandler:^(id value, NSError *error) {
        if (error) NSLog(@"%@ during %@: %@", script, action, error.localizedDescription);
    }];
    waitFor(kind, ^BOOL{ return window.attachedSheet != nil; });
    if ([action isEqual:@"remove"]) assert([host closeWebViewInWindow:1 label:@"child"]);
    else if ([action isEqual:@"close"]) [host closeWindowWithId:1];
    else [host stop];
    waitFor(@"detached sheet", ^BOOL{ return !window.attachedSheet && !ui.dialogs.count && !NSPrintOperation.currentOperation; });
    assert(observer.replies == (print ? 0 : 1) && !ui.printOperation);
    if (![action isEqual:@"close"]) [host closeWindowWithId:1];
    assert(!host.windows[@1]);
}

// The page UI shares presentation code with the application's asynchronous
// dialogs. Drive the app ABI and collect each result through its poll API.
static void checkAppDialogs(NativeSdkAppKitHost *host) {
    native_sdk_appkit_host_t *handle = (__bridge native_sdk_appkit_host_t *)host;
    native_sdk_appkit_open_dialog_opts_t open = {0};
    native_sdk_appkit_save_dialog_opts_t save = {0};
    native_sdk_appkit_message_dialog_opts_t message = { .message = "App message", .message_len = 11 };
    for (NSNumber *kind in @[@(NATIVE_SDK_APPKIT_DIALOG_OPEN), @(NATIVE_SDK_APPKIT_DIALOG_SAVE),
                              @(NATIVE_SDK_APPKIT_DIALOG_MESSAGE)]) {
        native_sdk_appkit_dialog_request_t request = { .id = 12, .parent_window_id = 1, .kind = kind.intValue,
            .open_opts = &open, .save_opts = &save, .message_opts = &message };
        assert(native_sdk_appkit_request_dialog(handle, &request));
        NativeSdkDialog *dialog = host.dialogs[@12];
        waitFor(@"application sheet", ^BOOL{ return host.window.attachedSheet != nil; });
        if (dialog.alert) [dialog.alert.buttons.firstObject performClick:nil];
        else [dialog.panel cancel:nil];
        __block native_sdk_appkit_dialog_result_t result;
        waitFor(@"application dialog result", ^BOOL{ return native_sdk_appkit_poll_dialog_result(handle, NULL, 0, &result); });
        assert(result.id == 12);
        if (request.kind == NATIVE_SDK_APPKIT_DIALOG_MESSAGE) {
            assert(result.outcome == NATIVE_SDK_APPKIT_DIALOG_SELECTED && result.button == 0);
        } else assert(result.outcome == NATIVE_SDK_APPKIT_DIALOG_CANCELLED);
    }
}

int main(void) {
    @autoreleasepool {
        alarm(240);
        [NSApplication sharedApplication];
        [NSApp finishLaunching];
        NativeSdkAppKitHost *host = makeHost();
        for (NSString *label in @[@"main", @"trusted", @"isolated"]) {
            WKWebView *view = makeView(host, label, [label isEqual:@"trusted"]);
            checkAlerts(view);
            checkFiles(view);
            checkPrint(view, label);
            if ([label isEqual:@"main"]) {
                checkFallback(host, view, YES);
                checkFallback(host, view, NO);
            }
        }
        checkAppDialogs(host);
        [host closeWindowWithId:1];
        for (NSString *action in @[@"remove", @"close", @"stop"]) {
            for (NSString *kind in @[@"alert", @"confirm", @"prompt", @"file", @"print"]) {
                @autoreleasepool { checkTeardown(kind, action); }
            }
        }
        puts("Page UI passed in main and child WebViews, including modal fallback, printed text and teardown");
    }
    return 0;
}
