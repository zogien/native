#ifndef NATIVE_SDK_DIALOG_BUTTONS_H
#define NATIVE_SDK_DIALOG_BUTTONS_H

/* Values cross the host ABI as MessageDialogResult. Only roles of visible
 * buttons are stored, in the order given to NSAlert or GtkAlertDialog. */
enum {
    NATIVE_SDK_DIALOG_PRIMARY = 0,
    NATIVE_SDK_DIALOG_SECONDARY = 1,
    NATIVE_SDK_DIALOG_TERTIARY = 2,
};

typedef struct {
    int roles[3];
    int count;
} native_sdk_dialog_buttons_t;

static inline native_sdk_dialog_buttons_t native_sdk_dialog_buttons(int has_secondary, int has_tertiary) {
    native_sdk_dialog_buttons_t buttons = { { NATIVE_SDK_DIALOG_PRIMARY }, 1 };
    if (has_secondary) buttons.roles[buttons.count++] = NATIVE_SDK_DIALOG_SECONDARY;
    if (has_tertiary) buttons.roles[buttons.count++] = NATIVE_SDK_DIALOG_TERTIARY;
    return buttons;
}

static inline int native_sdk_dialog_button_role(native_sdk_dialog_buttons_t buttons, int index) {
    return index >= 0 && index < buttons.count ? buttons.roles[index] : -1;
}

/* The C options use zero (also primary) for an unspecified cancel role. */
static inline int native_sdk_dialog_cancel_index(native_sdk_dialog_buttons_t buttons, int cancel_role) {
    for (int i = 1; i < buttons.count; i++) {
        if (buttons.roles[i] == cancel_role) return i;
    }
    return -1;
}

#endif
