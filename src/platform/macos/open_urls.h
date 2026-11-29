#import "appkit_host.h"
#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

// The SDK delegate runs on the main thread. Retain the immutable URLs until
// their turn on one FIFO, including the wait for a core that is still starting.
static void NativeSdkOpenURLs(NSArray<NSURL *> *urls, native_sdk_open_urls_callback_t deliver) {
    if (!deliver || !urls.count) return;
    uint64_t receivedMs = clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000;
    static dispatch_once_t once;
    static dispatch_queue_t queue;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("native-sdk.app.open-urls", DISPATCH_QUEUE_SERIAL);
    });
    NSArray<NSURL *> *batch = [urls copy];
    dispatch_async(queue, ^{
        @autoreleasepool {
            NSMutableData *fields = [NSMutableData data];
            for (NSURL *url in batch) {
                NSString *value = url.isFileURL ? url.path : url.absoluteString;
                NSData *bytes = [value dataUsingEncoding:NSUTF8StringEncoding];
                if (!bytes.length || memchr(bytes.bytes, 0, bytes.length)) {
                    fprintf(stderr, "warning: dropped 1 system open item with an invalid path or URL\n");
                    continue;
                }
                [fields appendBytes:"" length:1];
                [fields appendData:bytes];
            }
            if (fields.length) deliver((const uint8_t *)fields.bytes, fields.length, receivedMs);
        }
    });
}
