/* App assets under a low open-file limit: a page that asks for hundreds of
 * distinct assets at once (a gallery) must get every one, however few files
 * the process may open. The view loads its page from an asset root in a
 * temporary folder through the host's zero:// scheme handler; once it has
 * loaded, the test lowers its own soft RLIMIT_NOFILE to 40 above what it
 * has open, far fewer than the requests in flight. The page checks:
 *
 *  1. 300 small text files through fetch() and 300 small PNGs through <img>,
 *     all at once (one chunk each: answered inside startURLSchemeTask:).
 *  2. 96 files of 600,000 bytes through fetch() at once (three chunks each,
 *     streamed from a worker), every body checked byte for byte.
 *  3. 24 of those streams aborted after their first chunk arrives, then a
 *     load after them. Whether an abort reaches the handler before its
 *     stream ends is up to WebKit; step 5 stops a stream deterministically.
 *
 * After each step no task is left in the handler's table of streaming
 * tasks. Then, with the main loop held so that streaming workers wait in
 * dispatch_sync, the way they do while WebKit starts a burst of tasks:
 *
 *  4. Test-driven tasks (no WebKit): 200 small answers end inside
 *     startURLSchemeTask: with no file left open; 64 streamed answers
 *     started at once leave no file open while they wait for the main
 *     queue, and never more than NativeSdkAssetReadSlots open at once; each
 *     ends with one didFinish and the whole file.
 *  5. A task stopped after its first chunk gets nothing more, and a task
 *     whose file is replaced, or rewritten in place, after its first chunk
 *     ends with one didFailWithError and no didFinish.
 *  6. The streamed read's file check: a chunk is read only from the file the
 *     answer began with, so a file replaced (new inode), resized or
 *     rewritten in place (new modification time) is refused, as is a read
 *     past its end or a missing file.
 *
 * A thread counts the process's open files during the bursts and prints the
 * peak. A watchdog names the step that stalled. */
#import "appkit_host.m"
#import <libproc.h>
#import <objc/runtime.h>
#import <sys/resource.h>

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

enum { kSmall = 300, kLarge = 96, kLargeBytes = 600000, kHeadroom = 40 };

/* The sampling thread's peak count of open files. */
static atomic_int peakOpenFiles;
static atomic_bool sampling;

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

static int openFiles(void) {
    static struct proc_fdinfo fds[4096];
    const int bytes = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, fds, sizeof fds);
    return bytes > 0 ? bytes / (int)sizeof(struct proc_fdinfo) : -1;
}

static uint8_t largeByte(uint32_t file, uint32_t at) {
    return (uint8_t)((at * 131u + file * 7u) % 251u);
}

static NSString *smallText(uint32_t file) {
    return [NSString stringWithFormat:@"small-%u\n%@", file, [@"" stringByPaddingToLength:1000 withString:@"x" startingAtIndex:0]];
}

/* An 8x8 PNG whose colour is its index. */
static NSData *smallPng(uint32_t file) {
    uint8_t pixels[8 * 8 * 4];
    for (int i = 0; i < 64; i++) {
        pixels[4 * i] = (uint8_t)(file & 0xff);
        pixels[4 * i + 1] = (uint8_t)(file >> 8);
        pixels[4 * i + 2] = (uint8_t)(i * 3);
        pixels[4 * i + 3] = 0xff;
    }
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixels, 8, 8, 8, 32, space, kCGImageAlphaPremultipliedLast);
    CGImageRef image = CGBitmapContextCreateImage(context);
    NSMutableData *out = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)out, CFSTR("public.png"), 1, NULL);
    CGImageDestinationAddImage(destination, image, NULL);
    check(CGImageDestinationFinalize(destination), @"encode a PNG");
    CFRelease(destination);
    CGImageRelease(image);
    CGContextRelease(context);
    CGColorSpaceRelease(space);
    return out;
}

static NSString *const kPage = @"<!doctype html><meta charset=\"utf-8\"><title>Asset Open Files Test</title><body><script>\n"
    "const SMALL = 300, LARGE = 96, LARGE_BYTES = 600000, ABORTED = 24;\n"
    "function fail(message) { throw new Error(message); }\n"
    "function smallText(i) { return 'small-' + i + '\\n' + 'x'.repeat(1000); }\n"
    "function largeByte(file, at) { return (at * 131 + file * 7) % 251; }\n"
    "async function settle(name, tasks) {\n"
    "  const results = await Promise.allSettled(tasks);\n"
    "  const failed = results.filter(function (r) { return r.status === 'rejected'; });\n"
    "  if (failed.length) fail(name + ': ' + failed.length + ' of ' + tasks.length + ' failed, first: ' + failed[0].reason.message);\n"
    "}\n"
    "function image(i) {\n"
    "  return new Promise(function (resolve, reject) {\n"
    "    const img = new Image();\n"
    "    img.onload = function () { img.naturalWidth === 8 ? resolve() : reject(new Error('p/' + i + '.png is ' + img.naturalWidth + ' wide')); };\n"
    "    img.onerror = function () { reject(new Error('p/' + i + '.png did not load')); };\n"
    "    img.src = 'p/' + i + '.png';\n"
    "    document.body.appendChild(img);\n"
    "  });\n"
    "}\n"
    "async function text(i) {\n"
    "  const response = await fetch('t/' + i + '.txt', { cache: 'no-store' });\n"
    "  if (response.status !== 200) fail('t/' + i + '.txt status ' + response.status);\n"
    "  if (await response.text() !== smallText(i)) fail('t/' + i + '.txt body');\n"
    "}\n"
    "async function large(i) {\n"
    "  const response = await fetch('l/' + i + '.bin', { cache: 'no-store' });\n"
    "  if (response.status !== 200) fail('l/' + i + '.bin status ' + response.status);\n"
    "  const body = new Uint8Array(await response.arrayBuffer());\n"
    "  if (body.length !== LARGE_BYTES) fail('l/' + i + '.bin has ' + body.length + ' bytes');\n"
    "  for (let at = 0; at < body.length; at++) { if (body[at] !== largeByte(i, at)) fail('l/' + i + '.bin byte ' + at); }\n"
    "}\n"
    "async function cancelled(i) {\n"
    "  const controller = new AbortController();\n"
    "  try {\n"
    "    const response = await fetch('l/' + i + '.bin?cancel', { cache: 'no-store', signal: controller.signal });\n"
    "    const reader = response.body.getReader();\n"
    "    const first = await reader.read();\n"
    "    if (first.done || !first.value.length) fail('l/' + i + '.bin?cancel sent nothing');\n"
    "    controller.abort();\n"
    "    await reader.read();\n"
    "  } catch (error) {\n"
    "    if (error.name !== 'AbortError') throw error;\n"
    "  }\n"
    "}\n"
    "async function smallBurst() {\n"
    "  const tasks = [];\n"
    "  for (let i = 0; i < SMALL; i++) { tasks.push(image(i)); tasks.push(text(i)); }\n"
    "  await settle('small assets', tasks);\n"
    "  return 'pass';\n"
    "}\n"
    "async function largeBurst() {\n"
    "  const tasks = [];\n"
    "  for (let i = 0; i < LARGE; i++) tasks.push(large(i));\n"
    "  await settle('streamed assets', tasks);\n"
    "  return 'pass';\n"
    "}\n"
    "async function cancelBurst() {\n"
    "  const tasks = [];\n"
    "  for (let i = 0; i < ABORTED; i++) tasks.push(cancelled(i));\n"
    "  await settle('cancelled streams', tasks);\n"
    "  await large(LARGE - 1);\n"
    "  return 'pass';\n"
    "}\n"
    "</script>\n";

static NSHashTable *streamingTasks(NativeSdkAssetSchemeHandler *handler) {
    Ivar ivar = class_getInstanceVariable(NativeSdkAssetSchemeHandler.class, "_streaming");
    check(ivar != NULL, @"the handler's _streaming table");
    return object_getIvar(handler, ivar);
}

static void runStep(WKWebView *view, NativeSdkAssetSchemeHandler *handler, NSString *function) {
    __block BOOL done = NO;
    __block id result;
    __block NSError *failure;
    [view callAsyncJavaScript:[NSString stringWithFormat:@"return await %@();", function] arguments:@{} inFrame:nil
        inContentWorld:WKContentWorld.pageWorld completionHandler:^(id value, NSError *error) {
            result = value;
            failure = error;
            done = YES;
        }];
    waitFor(function, 120, ^BOOL{ return done; });
    if (failure) fail([NSString stringWithFormat:@"%@: %@", function, failure.userInfo[@"WKJavaScriptExceptionMessage"] ?: failure]);
    check([result isEqual:@"pass"], [NSString stringWithFormat:@"%@ answered %@", function, result]);
    /* Every task ended with one didFinish or didFailWithError, or was
     * stopped: none is left streaming. */
    waitFor([function stringByAppendingString:@": streams to end"], 30, ^BOOL{ return streamingTasks(handler).count == 0; });
}

/* The streamed read refuses a chunk of any file but the one its answer
 * began with. */
static void checkFileIdentity(NSString *folder) {
    NSString *path = [folder stringByAppendingPathComponent:@"identity.bin"];
    NSMutableData *bytes = [NSMutableData dataWithLength:600000];
    for (uint32_t at = 0; at < 600000; at++) ((uint8_t *)bytes.mutableBytes)[at] = largeByte(1, at);
    check([bytes writeToFile:path atomically:NO], @"write identity.bin");
    struct stat info;
    check(stat(path.fileSystemRepresentation, &info) == 0, @"stat identity.bin");
    NativeSdkAssetFileIdentity identity = NativeSdkAssetIdentityOf(&info);
    NSData *chunk = NativeSdkAssetReadChunk(path, identity, 262144, 262144);
    check(chunk.length == 262144 && memcmp(chunk.bytes, (uint8_t *)bytes.bytes + 262144, 262144) == 0, @"a chunk of an unchanged file");
    check(NativeSdkAssetReadChunk(path, identity, 599990, 100) == nil, @"a read past the end is refused");

    /* Replaced: the same bytes and modification time, a new inode. */
    NSString *other = [folder stringByAppendingPathComponent:@"identity.new"];
    check([bytes writeToFile:other atomically:NO], @"write identity.new");
    const struct timespec times[2] = { info.st_atimespec, info.st_mtimespec };
    check(utimensat(AT_FDCWD, other.fileSystemRepresentation, times, 0) == 0, @"copy the modification time");
    check(rename(other.fileSystemRepresentation, path.fileSystemRepresentation) == 0, @"replace identity.bin");
    check(NativeSdkAssetReadChunk(path, identity, 0, 1000) == nil, @"a replaced file is refused");

    /* Resized: the same inode and modification time, fewer bytes. */
    check(stat(path.fileSystemRepresentation, &info) == 0, @"stat the replacement");
    identity = NativeSdkAssetIdentityOf(&info);
    check(NativeSdkAssetReadChunk(path, identity, 0, 1000) != nil, @"a chunk of the replacement");
    check(truncate(path.fileSystemRepresentation, 500000) == 0, @"shrink identity.bin");
    const struct timespec kept[2] = { info.st_atimespec, info.st_mtimespec };
    check(utimensat(AT_FDCWD, path.fileSystemRepresentation, kept, 0) == 0, @"keep the modification time");
    check(NativeSdkAssetReadChunk(path, identity, 0, 1000) == nil, @"a resized file is refused");

    /* Rewritten in place: the same inode and size, a later modification time. */
    check(stat(path.fileSystemRepresentation, &info) == 0, @"stat the shrunk file");
    identity = NativeSdkAssetIdentityOf(&info);
    check(NativeSdkAssetReadChunk(path, identity, 0, 1000) != nil, @"a chunk of the shrunk file");
    const int fd = open(path.fileSystemRepresentation, O_WRONLY);
    check(fd >= 0 && pwrite(fd, "rewritten", 9, 0) == 9, @"rewrite identity.bin");
    close(fd);
    const struct timespec later[2] = { info.st_atimespec, { info.st_mtimespec.tv_sec + 1, info.st_mtimespec.tv_nsec } };
    check(utimensat(AT_FDCWD, path.fileSystemRepresentation, later, 0) == 0, @"move the modification time");
    check(NativeSdkAssetReadChunk(path, identity, 0, 1000) == nil, @"a rewritten file is refused");

    check(unlink(path.fileSystemRepresentation) == 0, @"remove identity.bin");
    check(NativeSdkAssetReadChunk(path, identity, 0, 1000) == nil, @"a missing file is refused");
}

/* A scheme task the test drives instead of WebKit: it records what the
 * handler calls on it and runs `onData` (on the main thread) after each
 * chunk. */
@interface NativeSdkTestSchemeTask : NSObject <WKURLSchemeTask>
@property(nonatomic, copy) NSURLRequest *request;
@property(nonatomic, strong) NSMutableData *body;
@property(nonatomic) NSInteger chunks;
@property(nonatomic) NSInteger finished;
@property(nonatomic) NSInteger failed;
@property(nonatomic) BOOL stopped;
@property(nonatomic) NSInteger callsAfterStop;
@property(nonatomic, copy) void (^onData)(NativeSdkTestSchemeTask *task);
@end

@implementation NativeSdkTestSchemeTask
- (void)didReceiveResponse:(NSURLResponse *)response {
    (void)response;
    if (self.stopped) self.callsAfterStop++;
}
- (void)didReceiveData:(NSData *)data {
    if (self.stopped) self.callsAfterStop++;
    [self.body appendData:data];
    self.chunks++;
    if (self.onData) self.onData(self);
}
- (void)didFinish {
    if (self.stopped) self.callsAfterStop++;
    self.finished++;
}
- (void)didFailWithError:(NSError *)error {
    (void)error;
    if (self.stopped) self.callsAfterStop++;
    self.failed++;
}
@end

static NativeSdkTestSchemeTask *startTask(NativeSdkAssetSchemeHandler *handler, WKWebView *view, NSString *path, void (^onData)(NativeSdkTestSchemeTask *)) {
    NativeSdkTestSchemeTask *task = [[NativeSdkTestSchemeTask alloc] init];
    task.request = [NSURLRequest requestWithURL:[NSURL URLWithString:[@"zero://app/" stringByAppendingString:path]]];
    task.body = [NSMutableData data];
    task.onData = onData;
    [handler webView:view startURLSchemeTask:task];
    return task;
}

static void startSampling(int from) {
    atomic_store(&peakOpenFiles, from);
    atomic_store(&sampling, true);
    [NSThread detachNewThreadWithBlock:^{
        static struct proc_fdinfo fds[4096];
        while (atomic_load(&sampling)) {
            const int bytes = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, fds, sizeof fds);
            const int now = bytes > 0 ? bytes / (int)sizeof(struct proc_fdinfo) : 0;
            if (now > atomic_load(&peakOpenFiles)) atomic_store(&peakOpenFiles, now);
            usleep(200);
        }
    }];
}

static int stopSampling(void) {
    atomic_store(&sampling, false);
    usleep(2000);
    return atomic_load(&peakOpenFiles);
}

static BOOL isLargeFile(NSData *body, uint32_t file) {
    if (body.length != kLargeBytes) return NO;
    const uint8_t *bytes = body.bytes;
    for (uint32_t at = 0; at < kLargeBytes; at++) {
        if (bytes[at] != largeByte(file, at)) return NO;
    }
    return YES;
}

/* The handler driven directly, the main loop held between calls. */
static void checkDirect(NativeSdkAssetSchemeHandler *handler, WKWebView *view, NSString *folder) {
    /* Small answers end inside startURLSchemeTask: and close their file. */
    const int before = openFiles();
    for (uint32_t i = 0; i < 200; i++) {
        NativeSdkTestSchemeTask *task = startTask(handler, view, [NSString stringWithFormat:@"t/%u.txt", i], nil);
        check(task.finished == 1 && task.failed == 0 && [task.body isEqual:[smallText(i) dataUsingEncoding:NSUTF8StringEncoding]],
            [NSString stringWithFormat:@"t/%u.txt answered inside startURLSchemeTask:", i]);
    }
    check(openFiles() <= before + 2, [NSString stringWithFormat:@"small answers left files open: %d before, %d after", before, openFiles()]);

    /* 64 streamed answers at once: their workers read a chunk and wait in
     * dispatch_sync for the held main queue, holding no file meanwhile. */
    const int base = openFiles();
    startSampling(base);
    NSMutableArray<NativeSdkTestSchemeTask *> *streams = [NSMutableArray array];
    for (uint32_t i = 0; i < 64; i++) [streams addObject:startTask(handler, view, [NSString stringWithFormat:@"l/%u.bin", i], nil)];
    usleep(500000);
    const int waiting = openFiles();
    const int peak = stopSampling();
    printf("streamed answers held: %d files open before, %d while 64 waited, peak %d\n", base, waiting, peak);
    fflush(stdout);
    check(waiting <= base + 2, [NSString stringWithFormat:@"64 waiting streams hold files: %d before, %d while waiting", base, waiting]);
    check(peak <= base + NativeSdkAssetReadSlots + 2, [NSString stringWithFormat:@"streamed reads opened %d files at once (%d before)", peak, base]);
    waitFor(@"the 64 streamed answers", 60, ^BOOL{
        for (NativeSdkTestSchemeTask *task in streams) {
            if (task.finished + task.failed == 0) return NO;
        }
        return YES;
    });
    for (uint32_t i = 0; i < 64; i++) {
        NativeSdkTestSchemeTask *task = streams[i];
        check(task.finished == 1 && task.failed == 0 && task.chunks == 3 && isLargeFile(task.body, i),
            [NSString stringWithFormat:@"l/%u.bin: %ld finished, %ld failed, %ld chunks, %lu bytes", i, (long)task.finished, (long)task.failed, (long)task.chunks, (unsigned long)task.body.length]);
    }

    /* Stopped after its first chunk: nothing more reaches it. */
    NativeSdkTestSchemeTask *stopped = startTask(handler, view, @"l/0.bin", ^(NativeSdkTestSchemeTask *task) {
        if (task.chunks != 1) return;
        [handler webView:view stopURLSchemeTask:task];
        task.stopped = YES;
    });
    waitFor(@"the stopped stream's first chunk", 30, ^BOOL{ return stopped.stopped; });
    spin(0.5);
    check(stopped.chunks == 1 && stopped.finished == 0 && stopped.failed == 0 && stopped.callsAfterStop == 0,
        [NSString stringWithFormat:@"a stopped task got %ld chunks, %ld finished, %ld failed", (long)stopped.chunks, (long)stopped.finished, (long)stopped.failed]);

    /* Replaced after its first chunk: the same bytes and modification time
     * under a new inode. The task fails once, with no didFinish. */
    NSData *original = [NSData dataWithContentsOfFile:[folder stringByAppendingPathComponent:@"l/1.bin"]];
    NSString *replacedPath = [folder stringByAppendingPathComponent:@"r/replaced.bin"];
    check([original writeToFile:replacedPath atomically:NO], @"write r/replaced.bin");
    NativeSdkTestSchemeTask *replaced = startTask(handler, view, @"r/replaced.bin", ^(NativeSdkTestSchemeTask *task) {
        if (task.chunks != 1) return;
        struct stat info;
        check(stat(replacedPath.fileSystemRepresentation, &info) == 0, @"stat r/replaced.bin");
        NSString *next = [replacedPath stringByAppendingString:@".new"];
        check([original writeToFile:next atomically:NO], @"write r/replaced.bin.new");
        const struct timespec times[2] = { info.st_atimespec, info.st_mtimespec };
        check(utimensat(AT_FDCWD, next.fileSystemRepresentation, times, 0) == 0, @"copy the modification time");
        check(rename(next.fileSystemRepresentation, replacedPath.fileSystemRepresentation) == 0, @"replace r/replaced.bin");
    });
    waitFor(@"the replaced stream to end", 30, ^BOOL{ return replaced.finished + replaced.failed > 0; });
    spin(0.2);
    check(replaced.failed == 1 && replaced.finished == 0 && replaced.chunks == 1,
        [NSString stringWithFormat:@"a replaced file's task: %ld chunks, %ld finished, %ld failed", (long)replaced.chunks, (long)replaced.finished, (long)replaced.failed]);

    /* Rewritten in place after its first chunk: the same inode and size, a
     * later modification time. */
    NSString *rewrittenPath = [folder stringByAppendingPathComponent:@"r/rewritten.bin"];
    check([original writeToFile:rewrittenPath atomically:NO], @"write r/rewritten.bin");
    NativeSdkTestSchemeTask *rewritten = startTask(handler, view, @"r/rewritten.bin", ^(NativeSdkTestSchemeTask *task) {
        if (task.chunks != 1) return;
        struct stat info;
        check(stat(rewrittenPath.fileSystemRepresentation, &info) == 0, @"stat r/rewritten.bin");
        const int fd = open(rewrittenPath.fileSystemRepresentation, O_WRONLY);
        check(fd >= 0 && pwrite(fd, "rewritten", 9, 300000) == 9, @"rewrite r/rewritten.bin");
        close(fd);
        const struct timespec later[2] = { info.st_atimespec, { info.st_mtimespec.tv_sec + 1, info.st_mtimespec.tv_nsec } };
        check(utimensat(AT_FDCWD, rewrittenPath.fileSystemRepresentation, later, 0) == 0, @"move the modification time");
    });
    waitFor(@"the rewritten stream to end", 30, ^BOOL{ return rewritten.finished + rewritten.failed > 0; });
    spin(0.2);
    check(rewritten.failed == 1 && rewritten.finished == 0 && rewritten.chunks == 1,
        [NSString stringWithFormat:@"a rewritten file's task: %ld chunks, %ld finished, %ld failed", (long)rewritten.chunks, (long)rewritten.finished, (long)rewritten.failed]);
    check(streamingTasks(handler).count == 0, @"no task left streaming");
}

int main(void) {
    @autoreleasepool {
        NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"native-sdk-asset-fd-limit-" stringByAppendingString:NSUUID.UUID.UUIDString]];
        NSFileManager *files = NSFileManager.defaultManager;
        for (NSString *sub in @[@"p", @"t", @"l", @"r"]) {
            check([files createDirectoryAtPath:[folder stringByAppendingPathComponent:sub] withIntermediateDirectories:YES attributes:nil error:NULL], @"asset folders");
        }
        check([[kPage dataUsingEncoding:NSUTF8StringEncoding] writeToFile:[folder stringByAppendingPathComponent:@"index.html"] atomically:NO], @"write index.html");
        for (uint32_t i = 0; i < kSmall; i++) {
            check([smallPng(i) writeToFile:[folder stringByAppendingFormat:@"/p/%u.png", i] atomically:NO], @"write a PNG");
            check([[smallText(i) dataUsingEncoding:NSUTF8StringEncoding] writeToFile:[folder stringByAppendingFormat:@"/t/%u.txt", i] atomically:NO], @"write a text file");
        }
        NSMutableData *large = [NSMutableData dataWithLength:kLargeBytes];
        for (uint32_t i = 0; i < kLarge; i++) {
            uint8_t *bytes = large.mutableBytes;
            for (uint32_t at = 0; at < kLargeBytes; at++) bytes[at] = largeByte(i, at);
            check([large writeToFile:[folder stringByAppendingFormat:@"/l/%u.bin", i] atomically:NO], @"write a large file");
        }

        native_sdk_appkit_host_t *handle = native_sdk_appkit_create(
            "asset-fd-limit", 14, "Asset Open Files", 16, "", 0, "", 0, 1, 0, 1,
            "Asset Open Files", 16, "dev.native.asset-fd-limit", 25, "", 0, "main", 4,
            0, 0, 640, 480, 0, 0, 0, 1, 0, 0, 0);
        NativeSdkAppKitHost *host = CFBridgingRelease(handle);
        [host focusWindowWithId:1];
        [host setAllowedNavigationOrigins:@[@"zero://app"] externalURLs:@[] externalAction:0];
        [host loadSource:@"" kind:2 assetRoot:folder entry:@"index.html" origin:@"zero://app" spaFallback:NO windowId:1];
        WKWebView *view = [host ensureMainWebViewForWindowId:1];
        check(view != nil, @"the main WebView");
        NativeSdkAssetSchemeHandler *handler = [host assetHandlerForWindowId:1];
        check(handler != nil, @"the window's asset handler");
        waitFor(@"the page", 15, ^BOOL{ return [view.title isEqual:@"Asset Open Files Test"] && !view.loading; });

        /* Fewer open files than requests in flight. */
        struct rlimit saved;
        check(getrlimit(RLIMIT_NOFILE, &saved) == 0, @"getrlimit");
        const int before = openFiles();
        check(before > 0, @"count open files");
        struct rlimit lowered = saved;
        lowered.rlim_cur = (rlim_t)(before + kHeadroom);
        check(setrlimit(RLIMIT_NOFILE, &lowered) == 0, @"lower RLIMIT_NOFILE");

        startSampling(before);
        runStep(view, handler, @"smallBurst");
        runStep(view, handler, @"largeBurst");
        runStep(view, handler, @"cancelBurst");
        printf("open files: %d before, soft limit %llu, peak %d during the page's bursts\n", before,
            (unsigned long long)lowered.rlim_cur, stopSampling());
        fflush(stdout);

        checkDirect(handler, view, folder);
        checkFileIdentity(folder);
        check(setrlimit(RLIMIT_NOFILE, &saved) == 0, @"restore RLIMIT_NOFILE");

        [host closeWindowWithId:1];
        [host stop];
        [files removeItemAtPath:folder error:NULL];
    }
    puts("PASS: macOS WebView asset bursts under a low open-file limit");
    return 0;
}
