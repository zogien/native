/* Exercise the pre-4.10 widgets through the host's normal request and
 * result queue. No files are written and no user interaction is needed. */
#include "gtk_host.c"

#if GTK_CHECK_VERSION(4, 10, 0)
#error "Run this test against the GTK 4.6 compatibility build"
#endif

static native_sdk_gtk_dialog_result_t collect(native_sdk_gtk_host_t *host, uint64_t id) {
    native_sdk_gtk_dialog_result_t result = {0};
    while (!native_sdk_gtk_poll_dialog_result(host, NULL, 0, &result))
        g_main_context_iteration(NULL, TRUE);
    g_assert_cmpuint(result.id, ==, id);
    g_assert_null(host->dialogs);
    return result;
}

int main(void) {
    gtk_init();
    native_sdk_gtk_host_t *host = g_new0(native_sdk_gtk_host_t, 1);
    const native_sdk_gtk_message_dialog_opts_t message = {
        .message = "100% complete", .message_len = 13,
        .tertiary_button = "Cancel", .tertiary_button_len = 6,
        .cancel_role = NATIVE_SDK_DIALOG_TERTIARY,
    };
    native_sdk_gtk_dialog_request_t request = { .kind = NATIVE_SDK_GTK_DIALOG_MESSAGE, .message_opts = &message };
    for (int i = 0; i < 3; ++i) {
        request.id++;
        g_assert_true(native_sdk_gtk_request_dialog(host, &request));
        GtkDialog *dialog = GTK_DIALOG(host->dialogs->dialog);
        if (i == 2) native_sdk_gtk_cancel_dialog(host, request.id);
        else gtk_dialog_response(dialog, i == 0 ? 0 : GTK_RESPONSE_DELETE_EVENT);
        native_sdk_gtk_dialog_result_t result = collect(host, request.id);
        if (i == 2) {
            g_assert_cmpint(result.outcome, ==, NATIVE_SDK_GTK_DIALOG_CANCELLED);
        } else {
            g_assert_cmpint(result.outcome, ==, NATIVE_SDK_GTK_DIALOG_SELECTED);
            g_assert_cmpint(result.button, ==, i ? NATIVE_SDK_DIALOG_TERTIARY : NATIVE_SDK_DIALOG_PRIMARY);
        }
    }

    native_sdk_gtk_open_dialog_opts_t open = {0};
    const native_sdk_gtk_save_dialog_opts_t save = { .default_name = "report.txt", .default_name_len = 10 };
    request.open_opts = &open;
    request.save_opts = &save;
    const GtkFileChooserAction actions[] = {
        GTK_FILE_CHOOSER_ACTION_OPEN, GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER, GTK_FILE_CHOOSER_ACTION_SAVE,
    };
    for (guint i = 0; i < G_N_ELEMENTS(actions); ++i) {
        request.id++;
        request.kind = actions[i] == GTK_FILE_CHOOSER_ACTION_SAVE ? NATIVE_SDK_GTK_DIALOG_SAVE : NATIVE_SDK_GTK_DIALOG_OPEN;
        open.allow_directories = actions[i] == GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER;
        g_assert_true(native_sdk_gtk_request_dialog(host, &request));
        GtkFileChooser *chooser = GTK_FILE_CHOOSER(host->dialogs->dialog);
        g_assert_cmpint(gtk_file_chooser_get_action(chooser), ==, actions[i]);
        g_assert_cmpint(gtk_file_chooser_get_select_multiple(chooser), ==, request.kind == NATIVE_SDK_GTK_DIALOG_OPEN);
        native_sdk_gtk_cancel_dialog(host, request.id);
        g_assert_cmpint(collect(host, request.id).outcome, ==, NATIVE_SDK_GTK_DIALOG_CANCELLED);
    }
    if (host->dialog_wake_source) g_source_remove(host->dialog_wake_source);
    g_free(host);
    return 0;
}
