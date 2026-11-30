/* Run the failure cases without opening anything, or manually exercise Launch Services:
 * zig build test-macos-open-path -- --default <scheme>
 * zig build test-macos-open-path -- --open <absolute path> [<absolute app path>] */
#import "open_path.h"
#import <objc/runtime.h>
#include <stdio.h>
#include <stdlib.h>

static int openPath(const char *path, const char *app) {
    // Workspace services need no window or initialized web engine.
    char host;
    return native_sdk_appkit_open_path((native_sdk_appkit_host_t *)&host, path, strlen(path), app, app ? strlen(app) : 0);
}

static int defaultApp(const char *scheme, char *buffer, size_t capacity, size_t *length) {
    char host;
    return native_sdk_appkit_default_app((native_sdk_appkit_host_t *)&host, scheme, strlen(scheme), buffer, capacity, length);
}

static void require(BOOL condition, const char *message) {
    if (!condition) {
        fprintf(stderr, "open-path-test: %s\n", message);
        exit(1);
    }
}

static void unexpectedLaunch(id self, SEL selector, ...) {
    fprintf(stderr, "open-path-test: unexpected %s\n", sel_getName(selector));
    exit(1);
}

static void checkFailures(void) {
    // Even a regression or an unexpected association on a runner must never launch an app.
    for (NSString *method in @[@"openURL:", @"openURLs:withApplicationAtURL:configuration:completionHandler:"]) {
        method_setImplementation(class_getInstanceMethod([NSWorkspace class], NSSelectorFromString(method)), (IMP)unexpectedLaunch);
    }
    char idBytes[1] = {42};
    size_t length = 1;
    require(defaultApp("native-sdk-unregistered-scheme", idBytes, sizeof(idBytes), &length) == -1, "unregistered scheme");
    require(!length && idBytes[0] == 42, "missing app wrote output");
    if ([[NSWorkspace sharedWorkspace] URLForApplicationToOpenURL:[NSURL URLWithString:@"https:"]]) {
        require(defaultApp("https", idBytes, sizeof(idBytes), &length) == -2, "short buffer");
        require(!length && idBytes[0] == 42, "short buffer wrote output");
    }
    require(defaultApp("", idBytes, sizeof(idBytes), &length) == 0, "empty scheme");

    NSFileManager *files = [NSFileManager defaultManager];
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    require([files createDirectoryAtPath:dir withIntermediateDirectories:NO attributes:nil error:nil], "create temporary folder");
    NSString *file = [dir stringByAppendingPathComponent:@"x.native-sdk-unassociated"];
    const char *path = file.fileSystemRepresentation;
    require(openPath(path, NULL) == -1, "missing path by association");
    require(openPath(path, "/missing.app") == -1, "missing path with an app");
    require([files createFileAtPath:file contents:[NSData data] attributes:nil], "create test file");
    require(openPath(path, NULL) == -2, "unassociated file");
    require(openPath(path, "relative.app") == -2, "relative app");
    require(openPath(path, [dir stringByAppendingPathComponent:@"absent.app"].fileSystemRepresentation) == -2, "missing app");
    require(openPath(path, dir.fileSystemRepresentation) == -2, "folder as app");
    require(openPath(path, path) == -2, "regular file as app");
    NSString *emptyApp = [dir stringByAppendingPathComponent:@"empty.app"];
    require([files createDirectoryAtPath:emptyApp withIntermediateDirectories:NO attributes:nil error:nil], "create empty .app folder");
    require(openPath(path, emptyApp.fileSystemRepresentation) == -2, "empty .app folder");
    require(openPath("", NULL) == 0, "empty path");
    if (geteuid() != 0) {
        require(chmod(path, 0) == 0, "make test file unreadable");
        require(openPath(path, NULL) == -3, "unreadable file");
    }
    require([files removeItemAtPath:dir error:nil], "clean temporary folder");
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 1) {
            checkFailures();
            puts("open-path-test: all checks passed");
            return 0;
        }
        if (argc == 3 && strcmp(argv[1], "--default") == 0) {
            char path[1024];
            size_t length = 0;
            int result = defaultApp(argv[2], path, sizeof(path), &length);
            printf("default %s: %d %.*s\n", argv[2], result, (int)length, path);
            return result != 1;
        }
        if ((argc == 3 || argc == 4) && strcmp(argv[1], "--open") == 0) {
            // A one-shot CLI must stay alive while Launch Services delivers an explicit open.
            const char *app = argc == 4 ? argv[3] : "";
            char host;
            int result = NativeSdkOpenPath((native_sdk_appkit_host_t *)&host, argv[2], strlen(argv[2]),
                                           app, strlen(app), ^(NSError *error) {
                dispatch_async(dispatch_get_main_queue(), ^{ exit(error != nil); });
            });
            printf("open %s: %d\n", argv[2], result);
            if (result == 1 && app[0]) dispatch_main();
            return result != 1;
        }
        fprintf(stderr, "usage: %s [--default <scheme> | --open <path> [<app>]]\n", argv[0]);
        return 2;
    }
}
