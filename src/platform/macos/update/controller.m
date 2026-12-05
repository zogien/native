#import "controller.h"
#import "authorization.h"
#import "session.h"

/* The authored runner identity is the right fallback for unbundled dev
 * executables. Once the process is inside a packaged .app, Info.plist is the
 * installed identity and must win: Finder/package tooling can legitimately
 * produce a bundle whose identifier differs from stale generated runner
 * source, and update feeds are bound to the bundle actually being replaced. */
static NSString *NativeSdkPackagedBundleIdentifier(void) {
    NSBundle *bundle = NSBundle.mainBundle;
    if (![[bundle.bundlePath pathExtension].lowercaseString isEqualToString:@"app"]) return nil;
    return bundle.bundleIdentifier.length > 0 ? bundle.bundleIdentifier : nil;
}

static NSString *NativeSdkUpdateString(const char *bytes, size_t length) {
    if (!bytes || length == 0) return @"";
    return [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding] ?: @"";
}

@interface NativeSdkUpdateController ()
@property(nonatomic, weak) id<NativeSdkUpdateHost> host;
@property(nonatomic, copy) NSString *bundleIdentifier;
@property(nonatomic, copy) NSString *displayName;
@property(nonatomic, copy) NSString *appVersion;
@property(nonatomic, strong) NSString *updateFeedURL;
@property(nonatomic, copy) NSString *updateChannel;
@property(nonatomic, strong) NSString *updatePublicKey;
@property(nonatomic, strong) NSString *updateTarget;
@property(nonatomic, assign) BOOL updateCheckOnStart;
@property(nonatomic, assign) BOOL updateCheckRunning;
@property(nonatomic, strong) NSURLSessionDownloadTask *updateFeedTask;
@property(nonatomic, strong) NSURLSessionDownloadTask *updateDownloadTask;
@property(nonatomic, strong) NSFileHandle *updateArchiveLock;
@property(nonatomic, strong) NSTimer *updateFeedLimitTimer;
@property(nonatomic, strong) NSTimer *updateDownloadLimitTimer;
@property(nonatomic, assign) uint64_t updateExpectedArchiveBytes;
@property(nonatomic, assign) BOOL updateDownloadCancelledByUser;
@property(nonatomic, assign) BOOL updateDownloadAlertIsAppModal;
@property(nonatomic, strong) NSAlert *updateDownloadAlert;
@end

@implementation NativeSdkUpdateController

- (instancetype)initWithHost:(id<NativeSdkUpdateHost>)host bundleIdentifier:(NSString *)bundleIdentifier
                 displayName:(NSString *)displayName version:(NSString *)version {
    self = [super init];
    if (!self) return nil;
    self.host = host;
    self.displayName = displayName;
    self.appVersion = version;
    NSString *configuredBundleIdentifier = bundleIdentifier.length > 0 ? bundleIdentifier : @"dev.native_sdk.app";
    self.bundleIdentifier = NativeSdkPackagedBundleIdentifier() ?: configuredBundleIdentifier;
    return self;
}

- (void)configureFeedURL:(const char *)feedURL length:(size_t)feedLength
               publicKey:(const char *)publicKey length:(size_t)keyLength
            checkOnStart:(BOOL)checkOnStart target:(const char *)target length:(size_t)targetLength
                 channel:(const char *)channel length:(size_t)channelLength {
    self.updateFeedURL = NativeSdkUpdateString(feedURL, feedLength);
    if (self.updateFeedURL.length) NativeUpdateCleanArchives(NSTemporaryDirectory(), NSBundle.mainBundle.bundleIdentifier);
    self.updatePublicKey = NativeSdkUpdateString(publicKey, keyLength);
    self.updateChannel = NativeSdkUpdateString(channel, channelLength);
    self.updateTarget = NativeSdkUpdateString(target, targetLength);
    self.updateCheckOnStart = checkOnStart;
}

- (BOOL)isConfigured {
    return self.updateFeedURL.length > 0 && self.updatePublicKey.length > 0;
}

- (void)addMenuItemToMenu:(NSMenu *)menu {
    if (!self.isConfigured) return;
    NSMenuItem *item = [menu addItemWithTitle:@"Check for Updates…" action:@selector(checkForUpdatesMenuItem:) keyEquivalent:@""];
    item.target = self;
    item.keyEquivalentModifierMask = 0;
}

- (void)checkOnStartIfConfigured {
    if (!self.updateCheckOnStart || !self.isConfigured) return;
    __weak NativeSdkUpdateController *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        [weakSelf checkForUpdatesUserInitiated:NO];
    });
}

- (void)invalidate {
    [self.updateFeedLimitTimer invalidate];
    [self.updateDownloadLimitTimer invalidate];
    [self.updateFeedTask cancel];
    [self.updateDownloadTask cancel];
}

- (void)checkForUpdatesMenuItem:(id)sender {
    (void)sender;
    [self checkForUpdatesUserInitiated:YES];
}

- (NSWindow *)updatePresentationWindow {
    NSWindow *keyWindow = NSApp.keyWindow;
    if (keyWindow.isVisible && !keyWindow.miniaturized) return keyWindow;
    for (NSWindow *window in NSApp.orderedWindows) {
        if (window.isVisible && !window.miniaturized) return window;
    }
    for (NSWindow *window in self.host.windows.allValues) {
        if (window.isVisible && !window.miniaturized) return window;
    }
    return nil;
}

- (void)presentUpdateAlert:(NSAlert *)alert completionHandler:(void (^)(NSModalResponse responseCode))completionHandler {
    [NSApp activateIgnoringOtherApps:YES];
    NSWindow *window = [self updatePresentationWindow];
    if (window) {
        [alert beginSheetModalForWindow:window completionHandler:completionHandler];
        return;
    }
    const NSModalResponse response = [alert runModal];
    if (completionHandler) completionHandler(response);
}

- (void)showUpdateError:(NSString *)message userInitiated:(BOOL)userInitiated {
    self.updateCheckRunning = NO;
    if (!userInitiated) {
        NSLog(@"Native SDK update check failed: %@", message ?: @"unknown error");
        return;
    }
    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleWarning;
    alert.messageText = @"Unable to Check for Updates";
    alert.informativeText = message ?: @"The update could not be checked.";
    [alert addButtonWithTitle:@"OK"];
    [self presentUpdateAlert:alert completionHandler:nil];
}

- (void)reportUpdateCheckFailure:(NSString *)message userInitiated:(BOOL)userInitiated {
    [self.host emitEvent:(native_sdk_appkit_event_t){
        .kind = NATIVE_SDK_APPKIT_EVENT_UPDATE_CHECK_FAILED,
        .update_error = message.UTF8String,
        .update_error_len = [message lengthOfBytesUsingEncoding:NSUTF8StringEncoding],
        .update_user_initiated = userInitiated,
    }];
    [self showUpdateError:message userInitiated:userInitiated];
}

- (BOOL)checkForUpdatesUserInitiated:(BOOL)userInitiated {
    if (!self.isConfigured) return NO;
    if (self.updateCheckRunning) return YES;
    NSString *bundlePath = NSBundle.mainBundle.bundlePath;
    if (![[bundlePath pathExtension].lowercaseString isEqualToString:@"app"]) {
        [self reportUpdateCheckFailure:@"Update checks run only from a packaged .app bundle." userInitiated:userInitiated];
        return YES;
    }
    NSURL *feedURL = [NSURL URLWithString:self.updateFeedURL];
    if (!feedURL || ![feedURL.scheme.lowercaseString isEqualToString:@"https"]) {
        [self reportUpdateCheckFailure:@"The update feed URL is invalid." userInitiated:userInitiated];
        return YES;
    }
    self.updateCheckRunning = YES;
    __weak NativeSdkUpdateController *weakSelf = self;
    NSMutableURLRequest *feedRequest = [NSMutableURLRequest requestWithURL:feedURL];
    [feedRequest setValue:@"bytes=0-65536" forHTTPHeaderField:@"Range"];
    self.updateFeedTask = [[NSURLSession sharedSession] downloadTaskWithRequest:feedRequest completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
        NativeSdkUpdateController *strongSelf = weakSelf;
        if (!strongSelf) return;
        NSDictionary *attributes = location ? [[NSFileManager defaultManager] attributesOfItemAtPath:location.path error:nil] : nil;
        unsigned long long feedBytes = attributes.fileSize;
        NSData *data = feedBytes > 0 && feedBytes <= 64 * 1024 ? [NSData dataWithContentsOfURL:location options:NSDataReadingMappedIfSafe error:nil] : nil;
        if (error || data.length == 0 || ![response.URL.scheme.lowercaseString isEqualToString:@"https"] || ![response isKindOfClass:[NSHTTPURLResponse class]] || ((NSHTTPURLResponse *)response).statusCode < 200 || ((NSHTTPURLResponse *)response).statusCode >= 300) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [strongSelf.updateFeedLimitTimer invalidate];
                strongSelf.updateFeedLimitTimer = nil;
                strongSelf.updateCheckRunning = NO;
                strongSelf.updateFeedTask = nil;
                [strongSelf reportUpdateCheckFailure:error.localizedDescription ?: @"The update feed could not be downloaded." userInitiated:userInitiated];
            });
            return;
        }
        NSMutableData *versionData = [NSMutableData dataWithLength:64];
        NSMutableData *archiveURLData = [NSMutableData dataWithLength:4096];
        NSMutableData *releaseNotesData = [NSMutableData dataWithLength:16 * 1024];
        native_sdk_update_verify_result_t verified = native_sdk_update_verify_feed(
            data.bytes, data.length,
            strongSelf.updatePublicKey.UTF8String, [strongSelf.updatePublicKey lengthOfBytesUsingEncoding:NSUTF8StringEncoding],
            strongSelf.bundleIdentifier.UTF8String, [strongSelf.bundleIdentifier lengthOfBytesUsingEncoding:NSUTF8StringEncoding],
            strongSelf.appVersion.UTF8String, [strongSelf.appVersion lengthOfBytesUsingEncoding:NSUTF8StringEncoding],
            strongSelf.updateTarget.UTF8String, [strongSelf.updateTarget lengthOfBytesUsingEncoding:NSUTF8StringEncoding],
            strongSelf.updateChannel.UTF8String, strongSelf.updateChannel.length,
            versionData.mutableBytes, versionData.length,
            archiveURLData.mutableBytes, archiveURLData.length,
            releaseNotesData.mutableBytes, releaseNotesData.length);
        dispatch_async(dispatch_get_main_queue(), ^{
            [strongSelf.updateFeedLimitTimer invalidate];
            strongSelf.updateFeedLimitTimer = nil;
            strongSelf.updateFeedTask = nil;
            if (verified.ok == 2) {
                strongSelf.updateCheckRunning = NO;
                if (userInitiated) {
                    NSAlert *alert = [[NSAlert alloc] init];
                    alert.messageText = [NSString stringWithFormat:@"%@ is up to date", strongSelf.displayName];
                    alert.informativeText = [NSString stringWithFormat:@"You’re running version %@.", strongSelf.appVersion];
                    [alert addButtonWithTitle:@"OK"];
                    [strongSelf presentUpdateAlert:alert completionHandler:nil];
                }
                return;
            }
            if (verified.ok != 1) {
                NSString *message = verified.error_code == 3 ? @"The update feed signature is invalid."
                    : verified.error_code == 5 ? @"The update feed belongs to another app."
                    : verified.error_code == 6 ? @"The update feed does not contain a release for this Mac."
                    : @"The update feed is malformed or cannot be verified.";
                [strongSelf reportUpdateCheckFailure:message userInitiated:userInitiated];
                return;
            }
            NSString *version = [[NSString alloc] initWithBytes:versionData.bytes length:verified.version_len encoding:NSUTF8StringEncoding];
            NSString *archiveURL = [[NSString alloc] initWithBytes:archiveURLData.bytes length:verified.archive_url_len encoding:NSUTF8StringEncoding];
            NSString *releaseNotes = [[NSString alloc] initWithBytes:releaseNotesData.bytes length:verified.release_notes_len encoding:NSUTF8StringEncoding] ?: @"";
            NSString *sha256 = [[NSString alloc] initWithBytes:verified.sha256 length:sizeof(verified.sha256) encoding:NSASCIIStringEncoding];
            if (!version || !archiveURL || !sha256) {
                [strongSelf reportUpdateCheckFailure:@"The verified update metadata could not be decoded." userInitiated:userInitiated];
                return;
            }
            NSAlert *alert = [[NSAlert alloc] init];
            alert.messageText = [NSString stringWithFormat:@"A new version of %@ is available", strongSelf.displayName];
            alert.informativeText = releaseNotes.length > 0
                ? [NSString stringWithFormat:@"Version %@\n\n%@", version, releaseNotes]
                : [NSString stringWithFormat:@"Version %@ is ready to install.", version];
            [alert addButtonWithTitle:@"Install Update"];
            [alert addButtonWithTitle:@"Later"];
            [strongSelf presentUpdateAlert:alert completionHandler:^(NSModalResponse responseCode) {
                if (responseCode == NSAlertFirstButtonReturn) {
                    [strongSelf downloadUpdateVersion:version archiveURL:archiveURL archiveBytes:verified.archive_bytes sha256:sha256 releaseNotes:releaseNotes envelope:data];
                } else {
                    strongSelf.updateCheckRunning = NO;
                }
            }];
        });
    }];
    [self.updateFeedTask resume];
    self.updateFeedLimitTimer = [NSTimer scheduledTimerWithTimeInterval:0.1 target:self selector:@selector(updateFeedLimitTimerFired:) userInfo:nil repeats:YES];
    return YES;
}

- (void)updateFeedLimitTimerFired:(NSTimer *)timer {
    (void)timer;
    if (!self.updateFeedTask) {
        [self.updateFeedLimitTimer invalidate];
        self.updateFeedLimitTimer = nil;
        return;
    }
    if (self.updateFeedTask.countOfBytesReceived > 64 * 1024) [self.updateFeedTask cancel];
}

static NSString *const NativeSdkManualUpdateMessage = @"This copy of the app can’t be updated automatically. Download and install the new version manually.";

- (void)downloadUpdateVersion:(NSString *)version archiveURL:(NSString *)archiveURL archiveBytes:(uint64_t)archiveBytes sha256:(NSString *)sha256 releaseNotes:(NSString *)releaseNotes envelope:(NSData *)envelope {
    (void)releaseNotes;
    if (NativeUpdateModeForBundle(NSBundle.mainBundle.bundlePath) == NativeUpdateReadOnly) {
        [self showUpdateError:NativeSdkManualUpdateMessage userInitiated:YES];
        return;
    }
    NSURL *url = [NSURL URLWithString:archiveURL];
    if (!url || ![url.scheme.lowercaseString isEqualToString:@"https"]) {
        [self showUpdateError:@"The update archive URL is invalid." userInitiated:YES];
        return;
    }
    NSAlert *progress = [[NSAlert alloc] init];
    progress.messageText = [NSString stringWithFormat:@"Downloading %@ %@…", self.displayName, version];
    progress.informativeText = @"The update will be verified before it is installed.";
    NSProgressIndicator *indicator = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(0, 0, 320, 20)];
    indicator.indeterminate = YES;
    indicator.style = NSProgressIndicatorStyleBar;
    [indicator startAnimation:nil];
    progress.accessoryView = indicator;
    [progress addButtonWithTitle:@"Cancel"];
    self.updateDownloadAlert = progress;
    self.updateExpectedArchiveBytes = archiveBytes;
    self.updateDownloadCancelledByUser = NO;
    self.updateDownloadAlertIsAppModal = NO;
    __weak NativeSdkUpdateController *weakSelf = self;
    self.updateDownloadTask = [[NSURLSession sharedSession] downloadTaskWithURL:url completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
        NativeSdkUpdateController *strongSelf = weakSelf;
        if (!strongSelf) return;
        NSURL *copied = nil;
        NSFileHandle *archiveLock = nil;
        NSError *copyError = error;
        if (!copyError && location && [response.URL.scheme.lowercaseString isEqualToString:@"https"] && [response isKindOfClass:[NSHTTPURLResponse class]] && ((NSHTTPURLResponse *)response).statusCode >= 200 && ((NSHTTPURLResponse *)response).statusCode < 300) {
            NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"%@%@.zip", [NSString stringWithFormat:@"native-update-%@-", NSBundle.mainBundle.bundleIdentifier], NSUUID.UUID.UUIDString]];
            copied = [NSURL fileURLWithPath:path];
            archiveLock = NativeUpdateKeepDownload(location.path, path, archiveBytes);
            if (!archiveLock) copied = nil;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            const BOOL cancelledByUser = strongSelf.updateDownloadCancelledByUser;
            strongSelf.updateDownloadCancelledByUser = NO;
            [strongSelf.updateDownloadLimitTimer invalidate];
            strongSelf.updateDownloadLimitTimer = nil;
            strongSelf.updateDownloadTask = nil;
            NSAlert *downloadAlert = strongSelf.updateDownloadAlert;
            if (downloadAlert.window.sheetParent) {
                [downloadAlert.window.sheetParent endSheet:downloadAlert.window returnCode:NSModalResponseOK];
            } else if (strongSelf.updateDownloadAlertIsAppModal && NSApp.modalWindow == downloadAlert.window) {
                [NSApp abortModal];
                [downloadAlert.window orderOut:nil];
            }
            strongSelf.updateDownloadAlertIsAppModal = NO;
            strongSelf.updateDownloadAlert = nil;
            if (cancelledByUser) {
                if (copied) [[NSFileManager defaultManager] removeItemAtURL:copied error:nil];
                strongSelf.updateCheckRunning = NO;
                return;
            }
            if (!copied || copyError) {
                [strongSelf showUpdateError:copyError.localizedDescription ?: @"The update archive could not be downloaded." userInitiated:YES];
                return;
            }
            [strongSelf installDownloadedUpdate:copied archiveLock:archiveLock version:version archiveBytes:archiveBytes sha256:sha256 envelope:envelope];
        });
    }];
    self.updateDownloadLimitTimer = [NSTimer scheduledTimerWithTimeInterval:0.1 target:self selector:@selector(updateDownloadLimitTimerFired:) userInfo:nil repeats:YES];
    NSWindow *presentationWindow = [self updatePresentationWindow];
    if (presentationWindow) {
        [progress beginSheetModalForWindow:presentationWindow completionHandler:^(NSModalResponse responseCode) {
            NativeSdkUpdateController *strongSelf = weakSelf;
            if (responseCode == NSAlertFirstButtonReturn && strongSelf.updateDownloadTask) {
                strongSelf.updateDownloadCancelledByUser = YES;
                [strongSelf.updateDownloadTask cancel];
            }
        }];
        [self.updateDownloadTask resume];
    } else {
        self.updateDownloadAlertIsAppModal = YES;
        [NSApp activateIgnoringOtherApps:YES];
        [self.updateDownloadTask resume];
        const NSModalResponse responseCode = [progress runModal];
        const BOOL completedByDownload = !self.updateDownloadAlertIsAppModal;
        self.updateDownloadAlertIsAppModal = NO;
        if (!completedByDownload && responseCode == NSAlertFirstButtonReturn && self.updateDownloadTask) {
            self.updateDownloadCancelledByUser = YES;
            [self.updateDownloadTask cancel];
        }
    }
}

- (void)updateDownloadLimitTimerFired:(NSTimer *)timer {
    (void)timer;
    if (!self.updateDownloadTask) {
        [self.updateDownloadLimitTimer invalidate];
        self.updateDownloadLimitTimer = nil;
        return;
    }
    if ((uint64_t)self.updateDownloadTask.countOfBytesReceived > self.updateExpectedArchiveBytes) [self.updateDownloadTask cancel];
}

static BOOL NativeSdkRunTask(NSString *launchPath, NSArray<NSString *> *arguments, NSString **output) {
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:launchPath];
    task.arguments = arguments;
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = pipe;
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) {
        if (output) *output = error.localizedDescription;
        return NO;
    }
    NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    if (output) *output = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
    return task.terminationStatus == 0;
}

static NSString *NativeSdkSigningTeamIdentifier(NSString *bundlePath) {
    SecStaticCodeRef code = NULL;
    CFDictionaryRef information = NULL;
    OSStatus status = SecStaticCodeCreateWithPath((__bridge CFURLRef)[NSURL fileURLWithPath:bundlePath], kSecCSDefaultFlags, &code);
    if (status == errSecSuccess) status = SecCodeCopySigningInformation(code, kSecCSSigningInformation, &information);
    NSString *result = nil;
    if (status == errSecSuccess && information) {
        CFTypeRef value = CFDictionaryGetValue(information, kSecCodeInfoTeamIdentifier);
        if (value && CFGetTypeID(value) == CFStringGetTypeID()) result = [(__bridge NSString *)value copy];
    }
    if (information) CFRelease(information);
    if (code) CFRelease(code);
    return result;
}

- (void)installDownloadedUpdate:(NSURL *)downloadURL archiveLock:(NSFileHandle *)archiveLock version:(NSString *)version archiveBytes:(uint64_t)archiveBytes sha256:(NSString *)sha256 envelope:(NSData *)envelope {
    NSString *bundlePath = NSBundle.mainBundle.bundlePath.stringByStandardizingPath;
    NSString *parentPath = bundlePath.stringByDeletingLastPathComponent;
    __weak NativeSdkUpdateController *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NativeSdkUpdateController *strongSelf = weakSelf;
        if (!strongSelf) return;
        NSFileManager *manager = [NSFileManager defaultManager];
        NativeUpdateMode mode = NativeUpdateModeForBundle(NSBundle.mainBundle.bundlePath);
        if (mode == NativeUpdateReadOnly || mode == NativeUpdateNotInstalled) {
            [manager removeItemAtURL:downloadURL error:nil];
            dispatch_async(dispatch_get_main_queue(), ^{
                [strongSelf showUpdateError:NativeSdkManualUpdateMessage userInitiated:YES];
            });
            return;
        }
        BOOL verified = mode == NativeUpdateAuthorized
            ? (sha256.length == 64 && NativeUpdateReadArchive(downloadURL.path.fileSystemRepresentation, archiveBytes, sha256.UTF8String, -1) == NativeUpdateArchiveOK)
            : native_sdk_update_verify_archive(downloadURL.path.UTF8String, [downloadURL.path lengthOfBytesUsingEncoding:NSUTF8StringEncoding], archiveBytes, sha256.UTF8String, [sha256 lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
        if (!verified) {
            [manager removeItemAtURL:downloadURL error:nil];
            dispatch_async(dispatch_get_main_queue(), ^{
                [strongSelf showUpdateError:@"The downloaded update did not match its signed size and SHA-256 digest." userInitiated:YES];
            });
            return;
        }
        if (mode == NativeUpdateAuthorized) {
            AuthorizationRef auth = NULL;
            OSStatus status = errAuthorizationDenied;
            BOOL submitted = NO;
            BOOL valid = NativeUpdateValidateZip(downloadURL.path, bundlePath, version);
            if (valid) {
                status = NativeUpdateAcquire(&auth);
                if (status == errAuthorizationSuccess)
                    submitted = NativeUpdateSubmit(auth, bundlePath, downloadURL.path, archiveBytes, sha256, version, envelope);
            }
            if (auth) AuthorizationFree(auth, kAuthorizationFlagDefaults);
            if (!submitted) [manager removeItemAtURL:downloadURL error:NULL];
            dispatch_async(dispatch_get_main_queue(), ^{
                strongSelf.updateCheckRunning = NO;
                if (submitted) {
                    strongSelf.updateArchiveLock = archiveLock;
                    [NSApp terminate:nil];
                } else if (status != errAuthorizationCanceled)
                    [strongSelf showUpdateError:valid ? @"The authorized update could not be started." : @"The update failed signature or version validation." userInitiated:YES];
            });
            return;
        }
        NSString *stagePath = [parentPath stringByAppendingPathComponent:[NSString stringWithFormat:@".%@.native-update-%@", bundlePath.lastPathComponent, NSUUID.UUID.UUIDString]];
        NSString *extractPath = [stagePath stringByAppendingPathComponent:@"extracted"];
        NSError *stageError = nil;
        if (![manager createDirectoryAtPath:extractPath withIntermediateDirectories:YES attributes:nil error:&stageError]) {
            [manager removeItemAtPath:stagePath error:nil];
            [manager removeItemAtURL:downloadURL error:nil];
            dispatch_async(dispatch_get_main_queue(), ^{ [strongSelf showUpdateError:stageError.localizedDescription userInitiated:YES]; });
            return;
        }
        NSString *taskOutput = nil;
        if (!NativeSdkRunTask(@"/usr/bin/ditto", @[ @"-x", @"-k", downloadURL.path, extractPath ], &taskOutput)) {
            [manager removeItemAtPath:stagePath error:nil];
            [manager removeItemAtURL:downloadURL error:nil];
            dispatch_async(dispatch_get_main_queue(), ^{ [strongSelf showUpdateError:taskOutput.length > 0 ? taskOutput : @"The update archive could not be extracted." userInitiated:YES]; });
            return;
        }
        [manager removeItemAtURL:downloadURL error:nil];
        NSError *listingError = nil;
        NSArray<NSString *> *entries = [manager contentsOfDirectoryAtPath:extractPath error:&listingError];
        NSMutableArray<NSString *> *appEntries = [NSMutableArray array];
        for (NSString *entry in entries ?: @[]) {
            if ([[entry pathExtension].lowercaseString isEqualToString:@"app"]) [appEntries addObject:entry];
        }
        if (listingError || entries.count != 1 || appEntries.count != 1) {
            [manager removeItemAtPath:stagePath error:nil];
            dispatch_async(dispatch_get_main_queue(), ^{ [strongSelf showUpdateError:@"The update archive must contain exactly one top-level .app bundle." userInitiated:YES]; });
            return;
        }
        NSString *candidatePath = [extractPath stringByAppendingPathComponent:appEntries.firstObject];
        NSNumber *candidateIsDirectory = nil;
        NSNumber *candidateIsSymlink = nil;
        [[NSURL fileURLWithPath:candidatePath] getResourceValue:&candidateIsDirectory forKey:NSURLIsDirectoryKey error:nil];
        [[NSURL fileURLWithPath:candidatePath] getResourceValue:&candidateIsSymlink forKey:NSURLIsSymbolicLinkKey error:nil];
        NSBundle *candidateBundle = [NSBundle bundleWithPath:candidatePath];
        if (!candidateIsDirectory.boolValue || candidateIsSymlink.boolValue || !candidateBundle || ![candidateBundle.bundleIdentifier isEqualToString:strongSelf.bundleIdentifier] || ![[candidateBundle objectForInfoDictionaryKey:@"CFBundleVersion"] isEqualToString:version]) {
            [manager removeItemAtPath:stagePath error:nil];
            dispatch_async(dispatch_get_main_queue(), ^{ [strongSelf showUpdateError:@"The update archive does not contain the expected app bundle and version." userInitiated:YES]; });
            return;
        }
        NSString *teamIdentifier = NativeSdkSigningTeamIdentifier(bundlePath);
        if (teamIdentifier.length > 0) {
            if ([teamIdentifier rangeOfCharacterFromSet:[[NSCharacterSet alphanumericCharacterSet] invertedSet]].location != NSNotFound ||
                [strongSelf.bundleIdentifier rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"\\\""]].location != NSNotFound) {
                [manager removeItemAtPath:stagePath error:nil];
                dispatch_async(dispatch_get_main_queue(), ^{ [strongSelf showUpdateError:@"The installed app’s signing identity cannot be represented safely." userInitiated:YES]; });
                return;
            }
            NSString *requirement = [NSString stringWithFormat:@"anchor apple generic and certificate leaf[subject.OU] = \"%@\" and identifier \"%@\"", teamIdentifier, strongSelf.bundleIdentifier];
            NSMutableArray<NSString *> *codesignArguments = [NSMutableArray arrayWithArray:@[ @"--verify", @"--deep", @"--strict" ]];
            if (requirement.length > 0) [codesignArguments addObject:[@"-R=" stringByAppendingString:requirement]];
            [codesignArguments addObject:candidatePath];
            if (!NativeSdkRunTask(@"/usr/bin/codesign", codesignArguments, &taskOutput)) {
                [manager removeItemAtPath:stagePath error:nil];
                dispatch_async(dispatch_get_main_queue(), ^{ [strongSelf showUpdateError:taskOutput.length > 0 ? taskOutput : @"The update’s Apple code signature does not match the installed app." userInitiated:YES]; });
                return;
            }
        }
        NSString *scriptPath = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"native-update-install-%@.sh", NSUUID.UUID.UUIDString]];
        NSString *backupPath = [parentPath stringByAppendingPathComponent:[NSString stringWithFormat:@".%@.native-update-backup-%@", bundlePath.lastPathComponent, NSUUID.UUID.UUIDString]];
        NSString *script = @"#!/bin/sh\nset -u\npid=\"$1\"\ncurrent=\"$2\"\ncandidate=\"$3\"\nbackup=\"$4\"\nstage=\"$5\"\ncount=0\nwhile /bin/kill -0 \"$pid\" 2>/dev/null; do\n  count=$((count + 1))\n  if [ \"$count\" -ge 600 ]; then /bin/rm -rf \"$stage\"; /bin/rm -f \"$0\"; exit 1; fi\n  /bin/sleep 0.1\ndone\nif /bin/mv \"$current\" \"$backup\" && /bin/mv \"$candidate\" \"$current\"; then\n  if /usr/bin/open \"$current\"; then\n    /bin/rm -rf \"$backup\" \"$stage\"\n    /bin/rm -f \"$0\"\n    exit 0\n  fi\n  /bin/rm -rf \"$current\"\n  /bin/mv \"$backup\" \"$current\"\nfi\nif [ -e \"$backup\" ] && [ ! -e \"$current\" ]; then /bin/mv \"$backup\" \"$current\"; fi\n/usr/bin/open \"$current\" >/dev/null 2>&1 || true\n/bin/rm -rf \"$stage\"\n/bin/rm -f \"$0\"\nexit 1\n";
        NSError *scriptError = nil;
        if (![script writeToFile:scriptPath atomically:YES encoding:NSUTF8StringEncoding error:&scriptError] || ![manager setAttributes:@{ NSFilePosixPermissions: @0700 } ofItemAtPath:scriptPath error:&scriptError]) {
            [manager removeItemAtPath:stagePath error:nil];
            dispatch_async(dispatch_get_main_queue(), ^{ [strongSelf showUpdateError:scriptError.localizedDescription userInitiated:YES]; });
            return;
        }
        NSTask *installer = [[NSTask alloc] init];
        installer.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
        installer.arguments = @[ scriptPath, [NSString stringWithFormat:@"%d", getpid()], bundlePath, candidatePath, backupPath, stagePath ];
        NSError *launchError = nil;
        if (![installer launchAndReturnError:&launchError]) {
            [manager removeItemAtPath:stagePath error:nil];
            [manager removeItemAtPath:scriptPath error:nil];
            dispatch_async(dispatch_get_main_queue(), ^{ [strongSelf showUpdateError:launchError.localizedDescription userInitiated:YES]; });
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });
    });
}

@end

// ---------------------------------------------------------------------------
// App-driven updates (`updates.mode = "app"`): the platform half of
// src/updater/engine.zig, reached through src/updater/macos.zig. Unlike the
// host flow above, nothing here shows UI; the engine calls these from its
// worker threads and from the app loop. The release stages beside the app,
// `<parent>/.<App.app>.native-update/`, so installing it is a rename on the
// same volume, and a helper installs it once this process exits.

enum {
    NativeSdkUpdateOk = 0,
    NativeSdkUpdateNetwork = 1,
    NativeSdkUpdateHttpStatus = 2,
    NativeSdkUpdateTooLarge = 3,
    NativeSdkUpdateCancelled = 4,
    NativeSdkUpdateDisk = 5,
};

static size_t NativeSdkUpdateCopy(NSString *value, char *output, size_t capacity) {
    const char *bytes = value.UTF8String;
    const size_t length = bytes ? strlen(bytes) : 0;
    if (length == 0 || length > capacity) return 0;
    memcpy(output, bytes, length);
    return length;
}

static NSString *NativeSdkUpdateBundlePath(void) {
    return NSBundle.mainBundle.bundlePath.stringByStandardizingPath;
}

static NSString *NativeSdkUpdateSiblingPath(NSString *suffix) {
    NSString *bundlePath = NativeSdkUpdateBundlePath();
    return [bundlePath.stringByDeletingLastPathComponent stringByAppendingPathComponent:[NSString stringWithFormat:@".%@.%@", bundlePath.lastPathComponent, suffix]];
}

static NSString *NativeSdkUpdateResultPath(NSString *bundleIdentifier) {
    NSURL *support = [[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    if (!support || bundleIdentifier.length == 0) return nil;
    return [[support.path stringByAppendingPathComponent:bundleIdentifier] stringByAppendingPathComponent:@".native-update-result"];
}

static BOOL NativeSdkUpdateURLAllowed(NSURL *url, BOOL allowLoopbackHttp) {
    NSString *scheme = url.scheme.lowercaseString;
    if ([scheme isEqualToString:@"https"]) return url.host.length > 0;
    if (!allowLoopbackHttp || ![scheme isEqualToString:@"http"]) return NO;
    NSString *host = url.host.lowercaseString;
    return [host isEqualToString:@"127.0.0.1"] || [host isEqualToString:@"::1"] || [host isEqualToString:@"localhost"];
}

/// The one app bundle a staged release unpacked to, when it is this app at
/// `version`; Info.plist is read directly because NSBundle caches bundles
/// by path and the staging path is reused.
static NSString *NativeSdkUpdateStagedBundle(NSString *stagePath, NSString *bundleIdentifier, NSString *version) {
    NSFileManager *manager = [NSFileManager defaultManager];
    NSArray<NSString *> *entries = [manager contentsOfDirectoryAtPath:stagePath error:nil];
    NSString *bundleName = nil;
    for (NSString *entry in entries ?: @[]) {
        if ([entry isEqualToString:@".native-staged"] || [entry isEqualToString:@".native-feed"]) continue;
        if (bundleName || ![[entry pathExtension].lowercaseString isEqualToString:@"app"]) return nil;
        bundleName = entry;
    }
    if (!bundleName) return nil;
    NSString *candidate = [stagePath stringByAppendingPathComponent:bundleName];
    NSNumber *isDirectory = nil;
    NSNumber *isSymlink = nil;
    [[NSURL fileURLWithPath:candidate] getResourceValue:&isDirectory forKey:NSURLIsDirectoryKey error:nil];
    [[NSURL fileURLWithPath:candidate] getResourceValue:&isSymlink forKey:NSURLIsSymbolicLinkKey error:nil];
    if (!isDirectory.boolValue || isSymlink.boolValue) return nil;
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[candidate stringByAppendingPathComponent:@"Contents/Info.plist"]];
    id identifier = info[@"CFBundleIdentifier"];
    id bundleVersion = info[@"CFBundleVersion"];
    if (![identifier isKindOfClass:[NSString class]] || ![identifier isEqualToString:bundleIdentifier]) return nil;
    if (![bundleVersion isKindOfClass:[NSString class]] || ![bundleVersion isEqualToString:version]) return nil;
    return candidate;
}

/// A Developer ID app accepts only a release signed by the same team, as
/// the host flow does; unsigned and ad-hoc installs rely on the feed's
/// Ed25519 signature alone.
static BOOL NativeSdkUpdateSignatureMatches(NSString *candidate, NSString *bundleIdentifier) {
    NSString *teamIdentifier = NativeSdkSigningTeamIdentifier(NativeSdkUpdateBundlePath());
    if (teamIdentifier.length == 0) return YES;
    if ([teamIdentifier rangeOfCharacterFromSet:[[NSCharacterSet alphanumericCharacterSet] invertedSet]].location != NSNotFound ||
        [bundleIdentifier rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"\\\""]].location != NSNotFound) return NO;
    NSString *requirement = [NSString stringWithFormat:@"anchor apple generic and certificate leaf[subject.OU] = \"%@\" and identifier \"%@\"", teamIdentifier, bundleIdentifier];
    return NativeSdkRunTask(@"/usr/bin/codesign", @[ @"--verify", @"--deep", @"--strict", [@"-R=" stringByAppendingString:requirement], candidate ], NULL);
}

typedef void (*NativeSdkUpdateProgressFn)(void *context, uint64_t received);
typedef int (*NativeSdkUpdateCancelledFn)(void *context);

@interface NativeSdkUpdateTransfer : NSObject <NSURLSessionDataDelegate>
@property(nonatomic) BOOL allowLoopbackHttp;
@property(nonatomic) uint64_t limit;
@property(nonatomic) uint64_t received;
@property(atomic) int result;
@property(nonatomic, strong) NSMutableData *data;
@property(nonatomic, strong) NSFileHandle *file;
@property(nonatomic) void *context;
@property(nonatomic) NativeSdkUpdateProgressFn progress;
@property(nonatomic, strong) dispatch_semaphore_t done;
@end

@implementation NativeSdkUpdateTransfer

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))completionHandler {
    (void)session;
    (void)response;
    if (NativeSdkUpdateURLAllowed(request.URL, self.allowLoopbackHttp)) {
        completionHandler(request);
        return;
    }
    self.result = NativeSdkUpdateNetwork;
    completionHandler(nil);
    [task cancel];
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    (void)session;
    (void)dataTask;
    NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
    if (!http || !NativeSdkUpdateURLAllowed(response.URL, self.allowLoopbackHttp)) {
        self.result = NativeSdkUpdateNetwork;
    } else if (http.statusCode < 200 || http.statusCode >= 300) {
        self.result = NativeSdkUpdateHttpStatus;
    } else if (response.expectedContentLength > 0 && (uint64_t)response.expectedContentLength > self.limit) {
        self.result = NativeSdkUpdateTooLarge;
    }
    completionHandler(self.result == NativeSdkUpdateOk ? NSURLSessionResponseAllow : NSURLSessionResponseCancel);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    (void)session;
    if (self.result != NativeSdkUpdateOk) return;
    if (data.length > self.limit - self.received) {
        self.result = NativeSdkUpdateTooLarge;
        [dataTask cancel];
        return;
    }
    if (self.file) {
        NSError *error = nil;
        if (![self.file writeData:data error:&error]) {
            self.result = NativeSdkUpdateDisk;
            [dataTask cancel];
            return;
        }
    } else {
        [self.data appendData:data];
    }
    self.received += data.length;
    if (self.progress) self.progress(self.context, self.received);
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    (void)session;
    (void)task;
    if (error && self.result == NativeSdkUpdateOk) self.result = NativeSdkUpdateNetwork;
    dispatch_semaphore_signal(self.done);
}

@end

/// GETs `url` through the user's network settings, waiting on the calling
/// (worker) thread and honoring `cancelled` while the transfer stalls.
static int NativeSdkUpdateTransferRun(NSURL *url, NativeSdkUpdateTransfer *transfer, void *context, NativeSdkUpdateCancelledFn cancelled) {
    NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.timeoutIntervalForRequest = 30;
    configuration.timeoutIntervalForResource = 60 * 60;
    configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    NSOperationQueue *queue = [[NSOperationQueue alloc] init];
    queue.maxConcurrentOperationCount = 1;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration delegate:transfer delegateQueue:queue];
    transfer.done = dispatch_semaphore_create(0);
    NSURLSessionDataTask *task = [session dataTaskWithURL:url];
    [task resume];
    while (dispatch_semaphore_wait(transfer.done, dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC)) != 0) {
        if (cancelled && cancelled(context) && transfer.result == NativeSdkUpdateOk) {
            transfer.result = NativeSdkUpdateCancelled;
            [task cancel];
        }
    }
    [session finishTasksAndInvalidate];
    return transfer.result;
}

// The download worker publishes this immutable descriptor before returning ready.
static NSDictionary *NativeSdkAuthorizedArchive;
static int NativeSdkArchiveLock = -1;
static BOOL NativeSdkAuthorizationRequired;

int native_sdk_macos_updates_eligibility(void) {
    @autoreleasepool {
        int mode = NativeUpdateModeForBundle(NSBundle.mainBundle.bundlePath);
        NativeSdkAuthorizationRequired = mode == NativeUpdateAuthorized;
        NativeUpdateCleanArchives(NSTemporaryDirectory(), NSBundle.mainBundle.bundleIdentifier);
        return mode;
    }
}

int native_sdk_macos_updates_restart_check(void) {
    @autoreleasepool {
        if (NativeUpdateModeForBundle(NSBundle.mainBundle.bundlePath) != NativeUpdateAuthorized) return 2;
        NSString *path = NativeSdkAuthorizedArchive[@"path"];
        struct stat st;
        return path && !lstat(path.fileSystemRepresentation, &st) && S_ISREG(st.st_mode) &&
            st.st_size == [NativeSdkAuthorizedArchive[@"size"] longLongValue] ? 0 : 1;
    }
}

const void *native_sdk_macos_updates_authorize(void) {
    AuthorizationRef auth = NULL;
    return NativeUpdateAcquire(&auth) == errAuthorizationSuccess ? auth : NULL;
}

void native_sdk_macos_updates_free_right(const void *auth) { AuthorizationFree(auth, kAuthorizationFlagDefaults); }

int native_sdk_macos_updates_submit(const void *auth) {
    @autoreleasepool {
        NSDictionary *release = NativeSdkAuthorizedArchive;
        NSString *bundle = NSBundle.mainBundle.bundlePath;
        if (!release || !NativeUpdateSubmit(auth, bundle, release[@"path"], [release[@"size"] unsignedLongLongValue],
                                            release[@"sha256"], release[@"version"], release[@"envelope"])) return 0;
        NSString *result = NativeSdkUpdateResultPath(NSBundle.mainBundle.bundleIdentifier);
        if (result && [NSFileManager.defaultManager createDirectoryAtPath:result.stringByDeletingLastPathComponent
            withIntermediateDirectories:YES attributes:nil error:NULL]) {
            NSString *record = [NSString stringWithFormat:@"pending %@ %@\n", NativeUpdateInfo(bundle)[@"CFBundleVersion"], release[@"version"]];
            [record writeToFile:result atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });
        return 1;
    }
}

static BOOL NativeSdkStagedVersionApplies(NSString *stage, NSString *version) {
    NSFileHandle *file = [NSFileHandle fileHandleForReadingAtPath:[stage stringByAppendingPathComponent:@".native-feed"]];
    NSData *envelope = [file readDataUpToLength:64 * 1024 + 1 error:NULL];
    if (file && (!envelope || envelope.length > 64 * 1024)) return NO;
    return NativeUpdateReleaseApplies(NSBundle.mainBundle.bundlePath, version, envelope, 0, NULL);
}

size_t native_sdk_macos_updates_staged_version(const char *bundle_id, size_t bundle_id_len, char *output, size_t capacity) {
    @autoreleasepool {
        NSString *stagePath = NativeSdkUpdateSiblingPath(@"native-update");
        NSString *version = [NSString stringWithContentsOfFile:[stagePath stringByAppendingPathComponent:@".native-staged"] encoding:NSUTF8StringEncoding error:nil];
        if (!NativeSdkStagedVersionApplies(stagePath, version) || !NativeSdkUpdateStagedBundle(stagePath, NativeSdkUpdateString(bundle_id, bundle_id_len), version)) return 0;
        return NativeSdkUpdateCopy(version, output, capacity);
    }
}

size_t native_sdk_macos_updates_take_last(const char *bundle_id, size_t bundle_id_len, char *output, size_t capacity) {
    @autoreleasepool {
        NSString *resultPath = NativeSdkUpdateResultPath(NativeSdkUpdateString(bundle_id, bundle_id_len));
        if (!resultPath) return 0;
        NSString *versions = NativeUpdateTakeResult(resultPath, NativeUpdateInfo(NSBundle.mainBundle.bundlePath)[@"CFBundleVersion"]);
        return versions ? NativeSdkUpdateCopy(versions, output, capacity) : 0;
    }
}

int native_sdk_macos_updates_fetch(const char *url, size_t url_len, int allow_loopback_http, uint8_t *output, size_t capacity, size_t *output_len) {
    @autoreleasepool {
        NSURL *target = [NSURL URLWithString:NativeSdkUpdateString(url, url_len)];
        if (!target || !NativeSdkUpdateURLAllowed(target, allow_loopback_http != 0)) return NativeSdkUpdateNetwork;
        NativeSdkUpdateTransfer *transfer = [[NativeSdkUpdateTransfer alloc] init];
        transfer.allowLoopbackHttp = allow_loopback_http != 0;
        transfer.limit = capacity;
        transfer.data = [NSMutableData data];
        const int result = NativeSdkUpdateTransferRun(target, transfer, NULL, NULL);
        if (result != NativeSdkUpdateOk) return result;
        memcpy(output, transfer.data.bytes, transfer.data.length);
        *output_len = transfer.data.length;
        return NativeSdkUpdateOk;
    }
}

int native_sdk_macos_updates_download(const char *url, size_t url_len, int allow_loopback_http, uint64_t limit, char *path_output, size_t path_capacity, size_t *path_len, void *context, NativeSdkUpdateProgressFn progress, NativeSdkUpdateCancelledFn cancelled) {
    @autoreleasepool {
        NSURL *target = [NSURL URLWithString:NativeSdkUpdateString(url, url_len)];
        if (!target || !NativeSdkUpdateURLAllowed(target, allow_loopback_http != 0)) return NativeSdkUpdateNetwork;
        NSString *prefix = NativeSdkAuthorizationRequired ? [NSString stringWithFormat:@"native-update-%@-", NSBundle.mainBundle.bundleIdentifier] : @"native-update-";
        NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"%@%@.zip", prefix, NSUUID.UUID.UUIDString]];
        NSFileManager *manager = [NSFileManager defaultManager];
        int fd = NativeUpdateCreateArchive(path);
        if (fd < 0) return NativeSdkUpdateDisk;
        NSFileHandle *file = [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES];
        NativeSdkUpdateTransfer *transfer = [[NativeSdkUpdateTransfer alloc] init];
        transfer.allowLoopbackHttp = allow_loopback_http != 0;
        transfer.limit = limit;
        transfer.file = file;
        transfer.context = context;
        transfer.progress = progress;
        if (NativeSdkAuthorizationRequired) {
            if (NativeSdkArchiveLock >= 0) close(NativeSdkArchiveLock);
            NativeSdkArchiveLock = fcntl(file.fileDescriptor, F_DUPFD_CLOEXEC, 0);
            if (NativeSdkArchiveLock < 0) {
                [manager removeItemAtPath:path error:NULL];
                return NativeSdkUpdateDisk;
            }
        }
        int result = NativeSdkUpdateTransferRun(target, transfer, context, cancelled);
        if (![file closeAndReturnError:nil] && result == NativeSdkUpdateOk) result = NativeSdkUpdateDisk;
        const size_t length = NativeSdkUpdateCopy(path, path_output, path_capacity);
        if (result == NativeSdkUpdateOk && length == 0) result = NativeSdkUpdateDisk;
        if (result != NativeSdkUpdateOk) {
            if (NativeSdkArchiveLock >= 0) close(NativeSdkArchiveLock);
            NativeSdkArchiveLock = -1;
            [manager removeItemAtPath:path error:nil];
            return result;
        }
        *path_len = length;
        return NativeSdkUpdateOk;
    }
}

int native_sdk_macos_updates_verify_zip(const char *path, size_t len, uint64_t size, const char *digest) {
    @autoreleasepool {
        return NativeUpdateReadArchive(NativeSdkUpdateString(path, len).fileSystemRepresentation, size, digest, -1);
    }
}

int native_sdk_macos_updates_stage_release(const char *archive_path, size_t archive_path_len, const char *bundle_id, size_t bundle_id_len, const char *version, size_t version_len, uint64_t size, const char *digest, const char *feed, size_t feed_len) {
    @autoreleasepool {
        NSData *envelope = [NSData dataWithBytes:feed length:feed_len];
        NSFileManager *manager = [NSFileManager defaultManager];
        NSString *bundleIdentifier = NativeSdkUpdateString(bundle_id, bundle_id_len);
        NSString *expectedVersion = NativeSdkUpdateString(version, version_len);
        if (!NativeUpdateReleaseApplies(NSBundle.mainBundle.bundlePath, expectedVersion, envelope, size, digest)) return 1;
        if (NativeSdkAuthorizationRequired) {
            NSString *path = NativeSdkUpdateString(archive_path, archive_path_len);
            if (!digest || !NativeUpdateValidateZip(path, NSBundle.mainBundle.bundlePath, expectedVersion)) return 1;
            NativeSdkAuthorizedArchive = @{@"path":path, @"size":@(size), @"sha256":NativeSdkUpdateString(digest, 64), @"version":expectedVersion, @"envelope":envelope};
            return 3; // retain the ZIP for this process's authorized restart
        }
        NSString *stagePath = NativeSdkUpdateSiblingPath(@"native-update");
        [manager removeItemAtPath:stagePath error:nil];
        if (![manager createDirectoryAtPath:stagePath withIntermediateDirectories:NO attributes:nil error:nil]) return 2;
        NSString *candidate = nil;
        if (NativeSdkRunTask(@"/usr/bin/ditto", @[ @"-x", @"-k", NativeSdkUpdateString(archive_path, archive_path_len), stagePath ], NULL)) {
            candidate = NativeSdkUpdateStagedBundle(stagePath, bundleIdentifier, expectedVersion);
        }
        if (!candidate || !NativeSdkUpdateSignatureMatches(candidate, bundleIdentifier)) {
            [manager removeItemAtPath:stagePath error:nil];
            return 1;
        }
        if ((envelope.length && ![envelope writeToFile:[stagePath stringByAppendingPathComponent:@".native-feed"] atomically:YES]) ||
            ![expectedVersion writeToFile:[stagePath stringByAppendingPathComponent:@".native-staged"] atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
            [manager removeItemAtPath:stagePath error:nil];
            return 2;
        }
        return 0;
    }
}

int native_sdk_macos_updates_stage(const char *archive_path, size_t archive_path_len, const char *bundle_id, size_t bundle_id_len, const char *version, size_t version_len) {
    return native_sdk_macos_updates_stage_release(archive_path, archive_path_len, bundle_id, bundle_id_len, version, version_len, 0, NULL, NULL, 0);
}

void native_sdk_macos_updates_discard(void) {
    @autoreleasepool {
        if (NativeSdkAuthorizationRequired) {
            NSString *path = NativeSdkAuthorizedArchive[@"path"];
            if (path) [NSFileManager.defaultManager removeItemAtPath:path error:NULL];
            NativeSdkAuthorizedArchive = nil;
            if (NativeSdkArchiveLock >= 0) close(NativeSdkArchiveLock);
            NativeSdkArchiveLock = -1;
            return;
        }
        [[NSFileManager defaultManager] removeItemAtPath:NativeSdkUpdateSiblingPath(@"native-update") error:nil];
    }
}

/// Starts the helper that waits for this process to exit, replaces the app
/// with the staged release (the old one returns if that fails), records
/// the switch for the new version to report, and with `relaunch` opens it.
int native_sdk_macos_updates_install(const char *bundle_id, size_t bundle_id_len, const char *from_version, size_t from_version_len, int relaunch) {
    @autoreleasepool {
        if (NativeUpdateModeForBundle(NSBundle.mainBundle.bundlePath) != NativeUpdateUser) return 0;
        NSFileManager *manager = [NSFileManager defaultManager];
        NSString *bundleIdentifier = NativeSdkUpdateString(bundle_id, bundle_id_len);
        NSString *stagePath = NativeSdkUpdateSiblingPath(@"native-update");
        NSString *version = [NSString stringWithContentsOfFile:[stagePath stringByAppendingPathComponent:@".native-staged"] encoding:NSUTF8StringEncoding error:nil];
        NSString *candidate = NativeSdkStagedVersionApplies(stagePath, version) ? NativeSdkUpdateStagedBundle(stagePath, bundleIdentifier, version) : nil;
        if (!candidate) return 0;
        NSString *scriptPath = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"native-update-install-%@.sh", NSUUID.UUID.UUIDString]];
        NSString *script = @"#!/bin/sh\n"
            "set -u\n"
            "pid=\"$1\"; current=\"$2\"; candidate=\"$3\"; backup=\"$4\"; stage=\"$5\"; relaunch=\"$6\"; result=\"$7\"; from=\"$8\"; to=\"$9\"\n"
            "count=0\n"
            "while /bin/kill -0 \"$pid\" 2>/dev/null; do\n"
            "  count=$((count + 1))\n"
            "  if [ \"$count\" -ge 600 ]; then /bin/rm -f \"$0\"; exit 1; fi\n"
            "  /bin/sleep 0.1\n"
            "done\n"
            "/bin/rm -rf \"$backup\"\n"
            "if /bin/mv \"$current\" \"$backup\"; then\n"
            "  if /bin/mv \"$candidate\" \"$current\"; then\n"
            "    if [ -n \"$result\" ]; then /bin/mkdir -p \"${result%/*}\" && /usr/bin/printf 'updated %s %s\\n' \"$from\" \"$to\" > \"$result\"; fi\n"
            "    if [ \"$relaunch\" != 1 ] || /usr/bin/open \"$current\"; then\n"
            "      /bin/rm -rf \"$backup\" \"$stage\"\n"
            "      /bin/rm -f \"$0\"\n"
            "      exit 0\n"
            "    fi\n"
            "    if [ -n \"$result\" ]; then /bin/rm -f \"$result\"; fi\n"
            "    /bin/rm -rf \"$current\"\n"
            "  fi\n"
            "  /bin/mv \"$backup\" \"$current\"\n"
            "fi\n"
            "/bin/rm -rf \"$stage\"\n"
            "if [ \"$relaunch\" = 1 ]; then /usr/bin/open \"$current\" >/dev/null 2>&1 || true; fi\n"
            "/bin/rm -f \"$0\"\n"
            "exit 1\n";
        if (![script writeToFile:scriptPath atomically:YES encoding:NSUTF8StringEncoding error:nil] ||
            ![manager setAttributes:@{ NSFilePosixPermissions: @0700 } ofItemAtPath:scriptPath error:nil]) {
            [manager removeItemAtPath:scriptPath error:nil];
            return 0;
        }
        NSTask *installer = [[NSTask alloc] init];
        installer.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
        installer.arguments = @[
            scriptPath,
            [NSString stringWithFormat:@"%d", getpid()],
            NativeSdkUpdateBundlePath(),
            candidate,
            NativeSdkUpdateSiblingPath(@"native-update-backup"),
            stagePath,
            relaunch ? @"1" : @"0",
            NativeSdkUpdateResultPath(bundleIdentifier) ?: @"",
            NativeSdkUpdateString(from_version, from_version_len),
            version,
        ];
        if (![installer launchAndReturnError:nil]) {
            [manager removeItemAtPath:scriptPath error:nil];
            return 0;
        }
        return 1;
    }
}
