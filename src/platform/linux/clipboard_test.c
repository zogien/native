/* The clipboard against the production GTK host: gtk_host.c is compiled
 * into this harness, which checks that
 *
 *  - a clipboard nobody owns, and one with nothing in the requested type,
 *    are empty reads, not failed ones;
 *  - text written is read back, and a short buffer learns its full length;
 *  - data written under another MIME type is read back under that type;
 *  - invalid arguments are refused as such.
 *
 * It needs a display whose clipboard nobody owns: CI runs it under Xvfb.
 * (GDK learns an X11 owner's types only once the main loop runs, so the
 * harness cannot tell an owned clipboard from an empty one up front.)
 * Exit status 0 means every check passed. */
#include "gtk_host.c"

static int failures;
static int checks;

#define CHECK(condition, ...)                                   \
    do {                                                        \
        checks++;                                               \
        if (!(condition)) {                                     \
            failures++;                                         \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
            fprintf(stderr, __VA_ARGS__);                       \
            fprintf(stderr, "\n");                              \
        }                                                       \
    } while (0)

static size_t read_mime(native_sdk_gtk_host_t *host, const char *mime, char *buffer, size_t buffer_len) {
    return native_sdk_gtk_clipboard_read_data(host, mime, strlen(mime), buffer, buffer_len);
}

static int write_mime(native_sdk_gtk_host_t *host, const char *mime, const char *bytes, size_t len) {
    return native_sdk_gtk_clipboard_write_data(host, mime, strlen(mime), bytes, len);
}

int main(void) {
    if (!gtk_init_check()) {
        fprintf(stderr, "clipboard-test: no display\n");
        return 1;
    }
    /* The clipboard entry points only check the host for presence. */
    int unused = 0;
    native_sdk_gtk_host_t *host = (native_sdk_gtk_host_t *)&unused;
    char buffer[256];
    size_t len = 0;

    len = read_mime(host, "text/plain", buffer, sizeof(buffer));
    CHECK(len == 0, "an unowned clipboard reads empty text, got %zu", len);
    len = read_mime(host, "text/html", buffer, sizeof(buffer));
    CHECK(len == 0, "an unowned clipboard reads empty HTML, got %zu", len);

    const char text[] = "native-sdk clipboard test \xe6\xb5\x8b\xe8\xaf\x95";
    const size_t text_len = sizeof(text) - 1;
    CHECK(write_mime(host, "text/plain", text, text_len) == 1, "write text");
    len = read_mime(host, "text/plain", buffer, sizeof(buffer));
    CHECK(len == text_len && memcmp(buffer, text, text_len) == 0, "read the text back, got %zu", len);
    char small[4];
    len = read_mime(host, "text/plain", small, sizeof(small));
    CHECK(len == text_len, "a short buffer learns the full length, got %zu", len);
    len = read_mime(host, "text/html", buffer, sizeof(buffer));
    CHECK(len == 0, "text alone reads empty HTML, got %zu", len);

    const char data[] = "{\"native\":\"sdk\"}";
    const size_t data_len = sizeof(data) - 1;
    CHECK(write_mime(host, "application/x-native-sdk-test", data, data_len) == 1, "write data under a custom type");
    len = read_mime(host, "application/x-native-sdk-test", buffer, sizeof(buffer));
    CHECK(len == data_len && memcmp(buffer, data, data_len) == 0, "read the data back, got %zu", len);
    len = read_mime(host, "text/plain", buffer, sizeof(buffer));
    CHECK(len == 0, "custom data alone reads empty text, got %zu", len);

    CHECK(native_sdk_gtk_clipboard_write_data(host, NULL, 0, text, text_len) == 0, "no type is an invalid write");
    CHECK(native_sdk_gtk_clipboard_write_data(host, "text/plain", 10, NULL, 4) == 0, "a length without bytes is an invalid write");
    CHECK(native_sdk_gtk_clipboard_read_data(host, "text/plain", 10, NULL, 0) == 0, "no buffer is an invalid read");

    fprintf(stderr, "clipboard-test: %d checks, %d failed\n", checks, failures);
    return failures == 0 ? 0 : 1;
}
