#pragma once
#import <AppKit/AppKit.h>
#import "../appkit_host.h"

@protocol NativeSdkUpdateHost <NSObject>
- (NSMutableDictionary<NSNumber *, NSWindow *> *)windows;
- (void)emitEvent:(native_sdk_appkit_event_t)event;
@end

@interface NativeSdkUpdateController : NSObject
- (instancetype)initWithHost:(id<NativeSdkUpdateHost>)host bundleIdentifier:(NSString *)bundleIdentifier
                 displayName:(NSString *)displayName version:(NSString *)version;
- (void)configureFeedURL:(const char *)feedURL length:(size_t)feedLength
               publicKey:(const char *)publicKey length:(size_t)keyLength
            checkOnStart:(BOOL)checkOnStart target:(const char *)target length:(size_t)targetLength
                 channel:(const char *)channel length:(size_t)channelLength;
- (void)addMenuItemToMenu:(NSMenu *)menu;
- (void)checkOnStartIfConfigured;
- (BOOL)checkForUpdatesUserInitiated:(BOOL)userInitiated;
- (void)invalidate;
@end
