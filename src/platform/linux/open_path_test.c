/* Opening paths with other apps against the production GTK host:
 * gtk_host.c is compiled into this harness, which checks, with nothing
 * launched,
 *
 *  - an unregistered URL scheme has no default app, and https answers an
 *    app or none, never a failure;
 *  - a path that does not exist is reported as missing, with or without
 *    an explicit app;
 *  - an app id that names no installed application reports no handler;
 *  - empty paths, a missing app pointer and a missing buffer are invalid
 *    calls.
 *
 * Opening that does launch an app is a manual check, run in a desktop
 * session as
 *
 *   linux-open-path-test --default <scheme>
 *   linux-open-path-test --open <path> [<app id>]
 *
 * which print the host's answer instead of running the checks. None of
 * the checks needs a display. Exit status 0 means every check passed. */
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

static int open_path(native_sdk_gtk_host_t *host, const char *path, const char *app) {
    return native_sdk_gtk_open_path(host, path, strlen(path), app, app ? strlen(app) : 0);
}

int main(int argc, char **argv) {
    if (argc == 3 && strcmp(argv[1], "--default") == 0) {
        gtk_init();
        char found[1024];
        size_t found_len = 0;
        /* The host is only checked for presence by these entry points. */
        native_sdk_gtk_host_t *host = (native_sdk_gtk_host_t *)&found_len;
        const int result = native_sdk_gtk_default_app(host, argv[2], strlen(argv[2]), found, sizeof(found), &found_len);
        printf("default %s: %d %.*s\n", argv[2], result, (int)found_len, found);
        return 0;
    }
    if ((argc == 3 || argc == 4) && strcmp(argv[1], "--open") == 0) {
        gtk_init();
        int unused = 0;
        printf("open %s: %d\n", argv[2], open_path((native_sdk_gtk_host_t *)&unused, argv[2], argc == 4 ? argv[3] : NULL));
        return 0;
    }

    int unused = 0;
    native_sdk_gtk_host_t *host = (native_sdk_gtk_host_t *)&unused;
    char id[1024];
    size_t id_len = 1;
    const char unregistered[] = "native-sdk-unregistered-scheme";
    CHECK(native_sdk_gtk_default_app(host, unregistered, sizeof(unregistered) - 1, id, sizeof(id), &id_len) == -1, "an unregistered scheme has no default app");
    CHECK(id_len == 0, "no id is written for a missing app");
    const int https = native_sdk_gtk_default_app(host, "https", 5, id, sizeof(id), &id_len);
    CHECK(https == 1 || https == -1, "https answers an app or none, got %d", https);
    CHECK(https != 1 || (id_len > 0 && id_len < sizeof(id)), "a found app id is not empty");

    const char *missing = "/nonexistent/native-sdk-open-path-test/missing.html";
    CHECK(open_path(host, missing, NULL) == -1, "a missing path by association");
    CHECK(open_path(host, missing, "native-sdk-unregistered.desktop") == -1, "a missing path with an app");

    char existing[] = "/tmp/native-sdk-open-path-test-XXXXXX";
    const int fd = mkstemp(existing);
    CHECK(fd >= 0, "a temp file");
    if (fd >= 0) close(fd);
    CHECK(open_path(host, existing, "native-sdk-unregistered.desktop") == -2, "an app id that names no installed app");

    CHECK(native_sdk_gtk_open_path(NULL, existing, strlen(existing), NULL, 0) == 0, "no host");
    CHECK(native_sdk_gtk_open_path(host, NULL, 0, NULL, 0) == 0, "no path");
    CHECK(native_sdk_gtk_open_path(host, existing, strlen(existing), NULL, 4) == 0, "an app length without an app");
    CHECK(native_sdk_gtk_default_app(host, "https", 5, NULL, 0, &id_len) == 0, "no buffer");
    unlink(existing);

    fprintf(stderr, "open-path-test: %d checks, %d failed\n", checks, failures);
    return failures == 0 ? 0 : 1;
}
