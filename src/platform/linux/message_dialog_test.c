#include "../dialog_buttons.h"
#include "alert_text.h"

static void expect_buttons(int secondary, int tertiary, int count, const int *roles) {
    native_sdk_dialog_buttons_t buttons = native_sdk_dialog_buttons(secondary, tertiary);
    g_assert_cmpint(buttons.count, ==, count);
    for (int i = 0; i < count; i++) {
        g_assert_cmpint(buttons.roles[i], ==, roles[i]);
        if (i > 0) g_assert_cmpint(native_sdk_dialog_cancel_index(buttons, roles[i]), ==, i);
        g_assert_cmpint(native_sdk_dialog_button_role(buttons, i), ==, roles[i]);
    }
    g_assert_cmpint(native_sdk_dialog_cancel_index(buttons, 0), ==, -1);
    if (!secondary) g_assert_cmpint(native_sdk_dialog_cancel_index(buttons, 1), ==, -1);
    if (!tertiary) g_assert_cmpint(native_sdk_dialog_cancel_index(buttons, 2), ==, -1);
    g_assert_cmpint(native_sdk_dialog_button_role(buttons, -1), ==, -1);
    g_assert_cmpint(native_sdk_dialog_button_role(buttons, count), ==, -1);
}

static void expect_text(const char *title, const char *message, const char *informative,
                        const char *heading, const char *detail) {
    native_sdk_gtk_alert_text_t text = native_sdk_gtk_alert_text(title, message, informative);
    g_assert_cmpstr(text.heading, ==, heading);
    g_assert_cmpstr(text.detail, ==, detail);
    g_free(text.detail);
}

int main(void) {
    /* Role numbers are the SDK's MessageDialogResult ABI. */
    expect_buttons(0, 0, 1, (int[]){0});
    expect_buttons(1, 0, 2, (int[]){0, 1});
    expect_buttons(0, 1, 2, (int[]){0, 2});
    expect_buttons(1, 1, 3, (int[]){0, 1, 2});

    expect_text(NULL, NULL, NULL, "", NULL);
    expect_text("Title", NULL, NULL, "Title", NULL);
    expect_text(NULL, "Body", NULL, "Body", NULL);
    expect_text(NULL, NULL, "More", "", "More");
    expect_text("Title", "Body", NULL, "Title", "Body");
    expect_text("Title", NULL, "More", "Title", "More");
    expect_text(NULL, "Body", "More", "Body", "More");
    expect_text("Title", "Body", "More", "Title", "Body\n\nMore");
    return 0;
}
