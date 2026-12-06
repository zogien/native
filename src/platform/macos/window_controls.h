#pragma once

#import <AppKit/AppKit.h>

static inline int NativeSdkSetWindowZoomed(NSDictionary<NSNumber *, NSWindow *> *windows, uint64_t window_id, int zoomed) {
    __block int result = 0;
    void (^change)(void) = ^{
        NSWindow *window = windows[@(window_id)];
        if (!window) return;
        if (!(window.styleMask & NSWindowStyleMaskResizable)) { result = -1; return; }
        if (!window.isVisible || window.isMiniaturized) { result = -2; return; }
        if (window.isZoomed != (zoomed != 0)) [window zoom:nil];
        result = 1;
    };
    if (NSThread.isMainThread) change();
    else dispatch_sync(dispatch_get_main_queue(), change);
    return result;
}

static inline int NativeSdkRequestWindowClose(NSDictionary<NSNumber *, NSWindow *> *windows, uint64_t window_id) {
    __block BOOL found = NO;
    void (^request)(void) = ^{
        NSWindow *window = windows[@(window_id)];
        if (!window) return;
        found = YES;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (windows[@(window_id)] == window) [window performClose:nil];
        });
    };
    if (NSThread.isMainThread) request();
    else dispatch_sync(dispatch_get_main_queue(), request);
    return found;
}
