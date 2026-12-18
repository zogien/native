#pragma once
#import <AppKit/AppKit.h>

static NSWindow *NativeSdkSheetParent(NSWindow *window) {
    return window.isVisible && !window.isMiniaturized && !window.attachedSheet ? window : nil;
}

static void NativeSdkNextModalTurn(void (^block)(void)) {
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, block);
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

/* [NSApp stop:] and stopModal take effect only after the loop handles its
 * next event; post an empty one so a stop requested from a timer or block
 * ends the loop now. */
static void NativeSdkPostEmptyEvent(void) {
    NSEvent *event = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                        location:NSZeroPoint
                                   modifierFlags:0
                                       timestamp:0
                                    windowNumber:0
                                         context:nil
                                         subtype:0
                                           data1:0
                                           data2:0];
    [NSApp postEvent:event atStart:NO];
}
