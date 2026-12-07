// Button setup and result handling shared by the system and Chromium hosts.
#import "appkit_host.h"
#import <AppKit/AppKit.h>
#include "../dialog_buttons.h"

static NSString *NativeSdkDialogString(const char *bytes, size_t len) {
    if (!bytes || len == 0) return nil;
    return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
}

static native_sdk_dialog_buttons_t NativeSdkAddAlertButtons(NSAlert *alert, const native_sdk_appkit_message_dialog_opts_t *opts) {
    NSString *labels[] = {
        NativeSdkDialogString(opts->primary_button, opts->primary_button_len) ?: @"OK",
        NativeSdkDialogString(opts->secondary_button, opts->secondary_button_len),
        NativeSdkDialogString(opts->tertiary_button, opts->tertiary_button_len),
    };
    native_sdk_dialog_buttons_t buttons = native_sdk_dialog_buttons(labels[1] != nil, labels[2] != nil);
    for (int i = 0; i < buttons.count; i++) [alert addButtonWithTitle:labels[buttons.roles[i]]];
    int cancelIndex = native_sdk_dialog_cancel_index(buttons, opts->cancel_role);
    if (cancelIndex >= 0) {
        // AppKit may already have given Escape to a button titled "Cancel".
        for (NSButton *button in alert.buttons) {
            if ([button.keyEquivalent isEqualToString:@"\e"]) button.keyEquivalent = @"";
        }
        alert.buttons[cancelIndex].keyEquivalent = @"\e";
        alert.buttons[cancelIndex].keyEquivalentModifierMask = 0;
    }
    return buttons;
}

static int NativeSdkAlertButtonRole(native_sdk_dialog_buttons_t buttons, NSModalResponse response) {
    if (response < NSAlertFirstButtonReturn || response > NSAlertThirdButtonReturn) return -1;
    return native_sdk_dialog_button_role(buttons, (int)(response - NSAlertFirstButtonReturn));
}

static int NativeSdkRunModalAlert(NSAlert *alert, native_sdk_dialog_buttons_t buttons) {
    int role = NativeSdkAlertButtonRole(buttons, [alert runModal]);
    return role >= 0 ? role : NATIVE_SDK_DIALOG_TERTIARY;
}
