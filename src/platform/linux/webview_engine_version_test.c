/* The WebKitGTK version the production GTK host reports: gtk_host.c is
 * compiled into this harness twice, with WebKitGTK and with the stub a
 * build without the web layer uses. It checks that
 *
 *  - with WebKitGTK, the answer is "major.minor.micro" of the running
 *    library, never older than the headers the host was built against
 *    (the library can be updated without a rebuild);
 *  - reading it starts no WebKit process;
 *  - with the stub, the answer is empty and still a success;
 *  - a buffer too small and missing arguments are invalid calls.
 *
 * No display is needed. Exit status 0 means every check passed. */
#include "gtk_host.c"

#include <dirent.h>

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

/* Processes whose parent is this one: WebKitGTK starts its web and
 * network processes as children. */
static int child_processes(void) {
    DIR *proc = opendir("/proc");
    if (!proc) return -1;
    const pid_t self = getpid();
    int count = 0;
    struct dirent *entry;
    while ((entry = readdir(proc)) != NULL) {
        if (entry->d_name[0] < '0' || entry->d_name[0] > '9') continue;
        char path[64];
        snprintf(path, sizeof(path), "/proc/%s/stat", entry->d_name);
        FILE *file = fopen(path, "r");
        if (!file) continue;
        char line[512];
        if (fgets(line, sizeof(line), file)) {
            /* pid (comm) state ppid ...: comm may hold spaces, so read
             * after the last ')'. */
            const char *close = strrchr(line, ')');
            int ppid = 0;
            if (close && sscanf(close + 1, " %*c %d", &ppid) == 1 && ppid == self) count++;
        }
        fclose(file);
    }
    closedir(proc);
    return count;
}

int main(void) {
    int unused = 0;
    native_sdk_gtk_host_t *host = (native_sdk_gtk_host_t *)&unused;
    char version[128];
    size_t len = 999;
    const int before = child_processes();
    CHECK(native_sdk_gtk_web_engine_version(host, version, sizeof(version), &len) == 1, "the host answers");
    CHECK(len < sizeof(version), "the answer fits");
    version[len < sizeof(version) ? len : 0] = '\0';
#if NATIVE_SDK_HAS_WEBKITGTK
    unsigned major = 0, minor = 0, micro = 0;
    char rest = 0;
    CHECK(sscanf(version, "%u.%u.%u%c", &major, &minor, &micro, &rest) == 3, "major.minor.micro, got \"%s\"", version);
    CHECK(major == webkit_get_major_version() && minor == webkit_get_minor_version() && micro == webkit_get_micro_version(), "the running library's version");
    CHECK(major == WEBKIT_MAJOR_VERSION && (minor > WEBKIT_MINOR_VERSION || (minor == WEBKIT_MINOR_VERSION && micro >= WEBKIT_MICRO_VERSION)),
          "no older than the headers %d.%d.%d, got %s", WEBKIT_MAJOR_VERSION, WEBKIT_MINOR_VERSION, WEBKIT_MICRO_VERSION, version);
    CHECK(child_processes() == before, "reading the version starts no WebKit process");

    char small[4];
    size_t small_len = 9;
    CHECK(native_sdk_gtk_web_engine_version(host, small, sizeof(small), &small_len) == 0, "a buffer too small is an invalid call");
    CHECK(small_len == 0, "nothing is reported for it");
    printf("WebKitGTK %s\n", version);
#else
    CHECK(len == 0, "a build without the web layer has no version, got \"%s\"", version);
    CHECK(child_processes() == before, "reading the version starts nothing");
#endif
    CHECK(native_sdk_gtk_web_engine_version(NULL, version, sizeof(version), &len) == 0, "no host");
    CHECK(native_sdk_gtk_web_engine_version(host, NULL, sizeof(version), &len) == 0, "no buffer");
    CHECK(native_sdk_gtk_web_engine_version(host, version, sizeof(version), NULL) == 0, "no length");

    if (failures > 0) {
        fprintf(stderr, "%d of %d checks failed\n", failures, checks);
        return 1;
    }
    printf("PASS: %d checks (%s)\n", checks, NATIVE_SDK_HAS_WEBKITGTK ? "WebKitGTK" : "stub");
    return 0;
}
