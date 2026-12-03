#ifndef NATIVE_SDK_GTK_ALERT_TEXT_H
#define NATIVE_SDK_GTK_ALERT_TEXT_H

#include <glib.h>

typedef struct {
    const char *heading;
    char *detail;
} native_sdk_gtk_alert_text_t;

/* The host passes NULL for empty fields. The heading borrows its input,
 * while the caller owns the detail and frees it with g_free. */
static inline native_sdk_gtk_alert_text_t native_sdk_gtk_alert_text(
    const char *title, const char *message, const char *informative
) {
    native_sdk_gtk_alert_text_t text = { .heading = title ? title : (message ? message : "") };
    const char *body = title ? message : NULL;
    text.detail = body && informative ? g_strjoin("\n\n", body, informative, NULL)
                                      : g_strdup(body ? body : informative);
    return text;
}

#endif
