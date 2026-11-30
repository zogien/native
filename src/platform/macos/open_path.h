// Compiled into both desktop hosts, which export the same C service table.
#import "appkit_host.h"
#import <AppKit/AppKit.h>
#include <errno.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int NativeSdkOpenPathErrno(int code) {
    switch (code) {
        case ENOENT: case ENOTDIR: return -1;
        case EACCES: case EPERM: return -3;
        default: return -4;
    }
}

static int NativeSdkOpenPath(native_sdk_appkit_host_t *host, const char *path, size_t path_len,
                             const char *app, size_t app_len, void (^completion)(NSError *)) {
    if (!host || !path || !path_len || (!app && app_len)) return 0;
    NSString *pathString = [[NSString alloc] initWithBytes:path length:path_len encoding:NSUTF8StringEncoding];
    if (![pathString hasPrefix:@"/"] || memchr(path, 0, path_len)) return 0;

    const char *fsPath = pathString.fileSystemRepresentation;
    struct stat info;
    if (stat(fsPath, &info) != 0) return NativeSdkOpenPathErrno(errno);
    BOOL directory = S_ISDIR(info.st_mode);
    if (access(fsPath, directory ? R_OK | X_OK : R_OK) != 0) return NativeSdkOpenPathErrno(errno);
    NSURL *fileURL = [NSURL fileURLWithPath:pathString isDirectory:directory];
    NSWorkspace *workspace = [NSWorkspace sharedWorkspace];
    if (!app_len) {
        // Asking Launch Services first avoids its chooser for unassociated files.
        if (!directory && ![workspace URLForApplicationToOpenURL:fileURL]) return -2;
        return [workspace openURL:fileURL] ? 1 : -4;
    }

    NSString *appPath = [[NSString alloc] initWithBytes:app length:app_len encoding:NSUTF8StringEncoding];
    if (![appPath hasPrefix:@"/"] || memchr(app, 0, app_len)) return -2;
    NSURL *appURL = [NSURL fileURLWithPath:appPath isDirectory:YES].URLByResolvingSymlinksInPath;
    NSNumber *isApplication = nil;
    if (![appURL getResourceValue:&isApplication forKey:NSURLIsApplicationKey error:NULL] ||
        !isApplication.boolValue || ![NSBundle bundleWithURL:appURL].bundleIdentifier.length) return -2;

    // The runtime acknowledges dispatch. The completion can outlive the host.
    [workspace openURLs:@[fileURL] withApplicationAtURL:appURL
          configuration:[NSWorkspaceOpenConfiguration configuration]
      completionHandler:^(NSRunningApplication *application, NSError *error) {
          if (error) NSLog(@"native-sdk: failed to open path: %@", error);
          if (completion) completion(error);
      }];
    return 1;
}

int native_sdk_appkit_open_path(native_sdk_appkit_host_t *host, const char *path, size_t path_len, const char *app, size_t app_len) {
    return NativeSdkOpenPath(host, path, path_len, app, app_len, nil);
}

int native_sdk_appkit_default_app(native_sdk_appkit_host_t *host, const char *scheme, size_t scheme_len, char *buffer, size_t buffer_len, size_t *out_len) {
    if (!host || !scheme || !scheme_len || !buffer || !out_len) return 0;
    *out_len = 0;
    NSString *name = [[NSString alloc] initWithBytes:scheme length:scheme_len encoding:NSUTF8StringEncoding];
    if (!name.length) return 0;
    NSURL *url = [NSURL URLWithString:[name stringByAppendingString:@":"]];
    if (!url.scheme.length) return 0;
    NSURL *app = [[NSWorkspace sharedWorkspace] URLForApplicationToOpenURL:url];
    if (!app) return -1;
    const char *path = app.fileSystemRepresentation;
    if (!path) return -2;
    size_t length = strlen(path);
    if (!length || length > buffer_len) return -2;
    memcpy(buffer, path, length);
    *out_len = length;
    return 1;
}
