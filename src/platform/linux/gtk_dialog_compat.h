#ifndef NATIVE_SDK_GTK_DIALOG_COMPAT_H
#define NATIVE_SDK_GTK_DIALOG_COMPAT_H

#include <gtk/gtk.h>

#if !GTK_CHECK_VERSION(4, 10, 0)
#include <stdarg.h>

/* Private subset of the GTK 4.10 dialog API used by gtk_host.c. Keep the
 * host's finish callbacks, button indices and cancellation path identical
 * on older GTK, including the nested loop used by blocking callers. */
typedef GtkFileChooserNative GtkFileDialog;
typedef GtkMessageDialog GtkAlertDialog;
#define GTK_FILE_DIALOG GTK_FILE_CHOOSER_NATIVE
#define GTK_ALERT_DIALOG GTK_MESSAGE_DIALOG

/* Both response signals and the host's explicit cancellations run on the
 * GTK thread. Disconnect before hiding the dialog or completing the task:
 * either can reenter the host. The task owns the source through finish. */
static void native_sdk_legacy_dialog_response(GObject *dialog, int response, GTask *task) {
    GCancellable *cancel = g_task_get_cancellable(task);
    g_signal_handlers_disconnect_by_data(dialog, task);
    if (cancel) g_signal_handlers_disconnect_by_data(cancel, task);
    if (GTK_IS_NATIVE_DIALOG(dialog)) {
        GtkFileChooser *chooser = GTK_FILE_CHOOSER(dialog);
        gpointer selection = NULL;
        if (response == GTK_RESPONSE_ACCEPT) {
            if (gtk_file_chooser_get_action(chooser) == GTK_FILE_CHOOSER_ACTION_SAVE)
                selection = gtk_file_chooser_get_file(chooser);
            else
                selection = gtk_file_chooser_get_files(chooser);
        }
        gtk_native_dialog_hide(GTK_NATIVE_DIALOG(dialog));
        if (selection) g_task_return_pointer(task, selection, g_object_unref);
        else g_task_return_new_error(task, G_IO_ERROR, G_IO_ERROR_CANCELLED, "File chooser dismissed");
    } else {
        /* Escape and window close select the configured cancel button.
         * Programmatic cancellation takes precedence via GCancellable. */
        if (response < 0)
            response = GPOINTER_TO_INT(g_object_get_data(dialog, "native-sdk-cancel-button")) - 1;
        gtk_window_destroy(GTK_WINDOW(dialog));
        if (response >= 0) g_task_return_int(task, response);
        else g_task_return_new_error(task, G_IO_ERROR, G_IO_ERROR_CANCELLED, "Message dismissed");
    }
    g_object_unref(task);
}

static void native_sdk_legacy_dialog_cancel(GCancellable *cancel, GTask *task) {
    (void)cancel;
    native_sdk_legacy_dialog_response(g_task_get_source_object(task), GTK_RESPONSE_CANCEL, task);
}

static void native_sdk_legacy_dialog_present(GObject *dialog, GtkWindow *parent, GCancellable *cancel,
        GAsyncReadyCallback callback, gpointer data) {
    GTask *task = g_task_new(dialog, cancel, callback, data);
    if (cancel && g_cancellable_is_cancelled(cancel)) {
        native_sdk_legacy_dialog_cancel(cancel, task);
        return;
    }
    g_signal_connect(dialog, "response", G_CALLBACK(native_sdk_legacy_dialog_response), task);
    if (cancel) g_signal_connect(cancel, "cancelled", G_CALLBACK(native_sdk_legacy_dialog_cancel), task);
    if (GTK_IS_NATIVE_DIALOG(dialog)) {
        gtk_native_dialog_set_transient_for(GTK_NATIVE_DIALOG(dialog), parent);
        gtk_native_dialog_set_modal(GTK_NATIVE_DIALOG(dialog), TRUE);
        gtk_native_dialog_show(GTK_NATIVE_DIALOG(dialog));
    } else {
        gtk_window_set_transient_for(GTK_WINDOW(dialog), parent);
        gtk_window_present(GTK_WINDOW(dialog));
    }
}

static inline GtkFileDialog *gtk_file_dialog_new(void) {
    return gtk_file_chooser_native_new(NULL, NULL, GTK_FILE_CHOOSER_ACTION_OPEN, NULL, NULL);
}

static inline void gtk_file_dialog_set_title(GtkFileDialog *dialog, const char *title) {
    gtk_native_dialog_set_title(GTK_NATIVE_DIALOG(dialog), title);
}

static inline void gtk_file_dialog_set_initial_folder(GtkFileDialog *dialog, GFile *folder) {
    gtk_file_chooser_set_current_folder(GTK_FILE_CHOOSER(dialog), folder, NULL);
}

static inline void gtk_file_dialog_set_initial_name(GtkFileDialog *dialog, const char *name) {
    gtk_file_chooser_set_action(GTK_FILE_CHOOSER(dialog), GTK_FILE_CHOOSER_ACTION_SAVE);
    gtk_file_chooser_set_current_name(GTK_FILE_CHOOSER(dialog), name);
}

static inline void gtk_file_dialog_save(GtkFileDialog *dialog, GtkWindow *parent, GCancellable *cancel,
        GAsyncReadyCallback callback, gpointer data) {
    gtk_file_chooser_set_action(GTK_FILE_CHOOSER(dialog), GTK_FILE_CHOOSER_ACTION_SAVE);
    native_sdk_legacy_dialog_present(G_OBJECT(dialog), parent, cancel, callback, data);
}

static inline void gtk_file_dialog_open_multiple(GtkFileDialog *dialog, GtkWindow *parent, GCancellable *cancel,
        GAsyncReadyCallback callback, gpointer data) {
    gtk_file_chooser_set_select_multiple(GTK_FILE_CHOOSER(dialog), TRUE);
    native_sdk_legacy_dialog_present(G_OBJECT(dialog), parent, cancel, callback, data);
}

static inline void gtk_file_dialog_select_multiple_folders(GtkFileDialog *dialog, GtkWindow *parent,
        GCancellable *cancel, GAsyncReadyCallback callback, gpointer data) {
    gtk_file_chooser_set_action(GTK_FILE_CHOOSER(dialog), GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER);
    gtk_file_dialog_open_multiple(dialog, parent, cancel, callback, data);
}

static inline GFile *gtk_file_dialog_save_finish(GtkFileDialog *dialog, GAsyncResult *result, GError **error) {
    g_return_val_if_fail(g_task_is_valid(result, dialog), NULL);
    return g_task_propagate_pointer(G_TASK(result), error);
}

static inline GListModel *gtk_file_dialog_open_multiple_finish(GtkFileDialog *dialog, GAsyncResult *result, GError **error) {
    g_return_val_if_fail(g_task_is_valid(result, dialog), NULL);
    return g_task_propagate_pointer(G_TASK(result), error);
}
#define gtk_file_dialog_select_multiple_folders_finish gtk_file_dialog_open_multiple_finish

static inline GtkAlertDialog *gtk_alert_dialog_new(const char *format, ...) {
    va_list args;
    va_start(args, format);
    char *message = g_strdup_vprintf(format, args);
    va_end(args);
    GtkWidget *dialog = gtk_message_dialog_new(NULL, GTK_DIALOG_MODAL, GTK_MESSAGE_OTHER, GTK_BUTTONS_NONE, "%s", message);
    g_free(message);
    /* GTK owns the toplevel until destroy. Give the caller its own ref. */
    return GTK_MESSAGE_DIALOG(g_object_ref(dialog));
}

static inline void gtk_alert_dialog_set_message(GtkAlertDialog *dialog, const char *message) {
    g_object_set(dialog, "text", message, NULL);
}

static inline void gtk_alert_dialog_set_detail(GtkAlertDialog *dialog, const char *detail) {
    gtk_message_dialog_format_secondary_text(dialog, "%s", detail);
}

static inline void gtk_alert_dialog_set_buttons(GtkAlertDialog *dialog, const char *const *labels) {
    for (int i = 0; labels[i]; ++i) gtk_dialog_add_button(GTK_DIALOG(dialog), labels[i], i);
}

static inline void gtk_alert_dialog_set_cancel_button(GtkAlertDialog *dialog, int button) {
    g_object_set_data(G_OBJECT(dialog), "native-sdk-cancel-button", GINT_TO_POINTER(button + 1));
}

static inline void gtk_alert_dialog_set_default_button(GtkAlertDialog *dialog, int button) {
    gtk_dialog_set_default_response(GTK_DIALOG(dialog), button);
}

static inline void gtk_alert_dialog_choose(GtkAlertDialog *dialog, GtkWindow *parent, GCancellable *cancel,
        GAsyncReadyCallback callback, gpointer data) {
    if (!gtk_dialog_get_widget_for_response(GTK_DIALOG(dialog), 0))
        gtk_dialog_add_button(GTK_DIALOG(dialog), "OK", 0);
    native_sdk_legacy_dialog_present(G_OBJECT(dialog), parent, cancel, callback, data);
}

static inline int gtk_alert_dialog_choose_finish(GtkAlertDialog *dialog, GAsyncResult *result, GError **error) {
    g_return_val_if_fail(g_task_is_valid(result, dialog), -1);
    return (int)g_task_propagate_int(G_TASK(result), error);
}

static inline void gtk_alert_dialog_show(GtkAlertDialog *dialog, GtkWindow *parent) {
    gtk_alert_dialog_choose(dialog, parent, NULL, NULL, NULL);
}
#endif
#endif
