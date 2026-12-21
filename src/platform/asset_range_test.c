#include "asset_range.h"
#include "web_resource.h"

#include <stdio.h>
#include <string.h>

static int failures = 0;

#define CHECK(condition) do { \
    if (!(condition)) { \
        fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #condition); \
        failures += 1; \
    } \
} while (0)

/* The answer for `header` (NULL: no Range header) and its Content-Range. */
static int expect(const char *header, uint64_t size, int status, uint64_t start, uint64_t length, const char *content_range) {
    const native_sdk_asset_range_t range = native_sdk_asset_range_resolve(header, header ? strlen(header) : 0, 0, size, 0);
    char value[NATIVE_SDK_ASSET_CONTENT_RANGE_MAX];
    const size_t value_len = native_sdk_asset_content_range(range, value);
    const int ok = range.status == status && range.start == start && range.length == length && range.size == size &&
        strcmp(value, content_range) == 0 && value_len == strlen(content_range);
    if (!ok) {
        fprintf(stderr, "Range %s of %llu bytes: got %d start %llu length %llu \"%s\", want %d start %llu length %llu \"%s\"\n",
            header ? header : "(none)", (unsigned long long)size, range.status, (unsigned long long)range.start,
            (unsigned long long)range.length, value, status, (unsigned long long)start, (unsigned long long)length, content_range);
    }
    return ok;
}

int main(void) {
    const native_sdk_resource_router_t route = {.prefix = "/host/", .length = 6};
    const char *origin = "zero://app";
    const char *path = native_sdk_resource_path(&route, "zero://app/host/a%20b?q", origin);
    CHECK(path && strcmp(path, "/host/a%20b?q") == 0);
    CHECK(native_sdk_resource_path(NULL, "zero://app/host/file", origin) == NULL);
    CHECK(native_sdk_resource_path(&route, "zero://app/hosted/file", origin) == NULL);
    CHECK(native_sdk_resource_path(&route, "zero://app/other?/host/", origin) == NULL);
    CHECK(native_sdk_resource_path(&route, "zero://app.example/host/file", origin) == NULL);
    CHECK(native_sdk_resource_path(&route, "zero://app:8000/host/file", origin) == NULL);
    CHECK(native_sdk_resource_path(&route, "zero://app/host/", origin) != NULL);

    /* No Range: the whole file. */
    CHECK(expect(NULL, 1000, 200, 0, 1000, ""));
    CHECK(expect("", 1000, 200, 0, 1000, ""));
    CHECK(expect(NULL, 0, 200, 0, 0, ""));

    /* The three single-range forms. */
    CHECK(expect("bytes=0-499", 1000, 206, 0, 500, "bytes 0-499/1000"));
    CHECK(expect("bytes=500-999", 1000, 206, 500, 500, "bytes 500-999/1000"));
    CHECK(expect("bytes=500-", 1000, 206, 500, 500, "bytes 500-999/1000"));
    CHECK(expect("bytes=-200", 1000, 206, 800, 200, "bytes 800-999/1000"));
    CHECK(expect("bytes=0-", 1000, 206, 0, 1000, "bytes 0-999/1000"));
    CHECK(expect("bytes=0-0", 1000, 206, 0, 1, "bytes 0-0/1000"));
    CHECK(expect("bytes=999-999", 1000, 206, 999, 1, "bytes 999-999/1000"));
    /* Media engines probe with the first two bytes. */
    CHECK(expect("bytes=0-1", 1000, 206, 0, 2, "bytes 0-1/1000"));

    /* Ends past the file are clamped to it. */
    CHECK(expect("bytes=500-5000", 1000, 206, 500, 500, "bytes 500-999/1000"));
    CHECK(expect("bytes=-5000", 1000, 206, 0, 1000, "bytes 0-999/1000"));
    CHECK(expect("bytes=-1000", 1000, 206, 0, 1000, "bytes 0-999/1000"));
    CHECK(expect("bytes=0-99999999999999999999999", 1000, 206, 0, 1000, "bytes 0-999/1000"));
    CHECK(expect("bytes=-99999999999999999999999", 1000, 206, 0, 1000, "bytes 0-999/1000"));

    /* Unsatisfiable: 416 naming the size. */
    CHECK(expect("bytes=1000-", 1000, 416, 0, 0, "bytes */1000"));
    CHECK(expect("bytes=1000-1999", 1000, 416, 0, 0, "bytes */1000"));
    CHECK(expect("bytes=5000-6000", 1000, 416, 0, 0, "bytes */1000"));
    CHECK(expect("bytes=-0", 1000, 416, 0, 0, "bytes */1000"));
    CHECK(expect("bytes=99999999999999999999999-", 1000, 416, 0, 0, "bytes */1000"));
    CHECK(expect("bytes=0-", 0, 416, 0, 0, "bytes */0"));
    /* A non-zero suffix of an empty file is satisfiable, but no 206 can
     * name an empty range: the whole (empty) file. */
    CHECK(expect("bytes=-5", 0, 200, 0, 0, ""));
    CHECK(expect("bytes=-0", 0, 416, 0, 0, "bytes */0"));
    CHECK(expect("bytes=0-0", 0, 416, 0, 0, "bytes */0"));
    CHECK(expect("bytes=1000-,2000-", 1000, 416, 0, 0, "bytes */1000"));

    /* Unit and whitespace: the unit is case-insensitive, whitespace may
     * surround the value and the list commas but not the numbers. */
    CHECK(expect("BYTES=0-9", 1000, 206, 0, 10, "bytes 0-9/1000"));
    CHECK(expect("Bytes=0-9", 1000, 206, 0, 10, "bytes 0-9/1000"));
    CHECK(expect("  bytes=0-9\t", 1000, 206, 0, 10, "bytes 0-9/1000"));
    CHECK(expect("bytes= 0-9 ", 1000, 206, 0, 10, "bytes 0-9/1000"));
    CHECK(expect("bytes=0-9,", 1000, 206, 0, 10, "bytes 0-9/1000"));
    CHECK(expect("bytes=,0-9", 1000, 206, 0, 10, "bytes 0-9/1000"));

    /* Ignored, so the whole file: another unit, malformed sets, a last
     * byte before the first. */
    CHECK(expect("items=0-9", 1000, 200, 0, 1000, ""));
    CHECK(expect("bytes", 1000, 200, 0, 1000, ""));
    CHECK(expect("bytes=", 1000, 200, 0, 1000, ""));
    CHECK(expect("bytes=,", 1000, 200, 0, 1000, ""));
    CHECK(expect("bytes =0-9", 1000, 200, 0, 1000, ""));
    CHECK(expect("bytes=-", 1000, 200, 0, 1000, ""));
    CHECK(expect("bytes=a-b", 1000, 200, 0, 1000, ""));
    CHECK(expect("bytes=0-9x", 1000, 200, 0, 1000, ""));
    CHECK(expect("bytes=0 -9", 1000, 200, 0, 1000, ""));
    CHECK(expect("bytes=--5", 1000, 200, 0, 1000, ""));
    CHECK(expect("bytes=+5-9", 1000, 200, 0, 1000, ""));
    CHECK(expect("bytes=9-0", 1000, 200, 0, 1000, ""));
    CHECK(expect("bytes=0-9,9-0", 1000, 200, 0, 1000, ""));
    CHECK(expect("bytes=0-9;5-6", 1000, 200, 0, 1000, ""));
    CHECK(expect("bytes=5000-4000", 1000, 200, 0, 1000, ""));

    /* Several ranges: the whole file, unless none is satisfiable. */
    CHECK(expect("bytes=0-9,20-29", 1000, 200, 0, 1000, ""));
    CHECK(expect("bytes=0-9, 5000-", 1000, 200, 0, 1000, ""));
    CHECK(expect("bytes=5000-,-10", 1000, 200, 0, 1000, ""));
    CHECK(expect("bytes=0-1,0-1", 1000, 200, 0, 1000, ""));

    /* If-Range: the asset carries no validator, so none matches and Range
     * is ignored. */
    {
        const char header[] = "bytes=0-9";
        const native_sdk_asset_range_t range = native_sdk_asset_range_resolve(header, sizeof(header) - 1, 1, 1000, 0);
        CHECK(range.status == 200 && range.start == 0 && range.length == 1000);
        const native_sdk_asset_range_t past = native_sdk_asset_range_resolve("bytes=5000-", 11, 1, 1000, 0);
        CHECK(past.status == 200 && past.length == 1000);
    }

    /* An open limit cuts only open-ended ranges, and only past it. */
    {
        struct {
            const char *header;
            uint64_t size;
            int status;
            uint64_t start;
            uint64_t length;
        } limited[] = {
            { "bytes=0-", 10000, 206, 0, 4096 },
            { "bytes=5000-", 10000, 206, 5000, 4096 },
            { "bytes=6000-", 10000, 206, 6000, 4000 },
            { "bytes=5904-", 10000, 206, 5904, 4096 },
            { "bytes=5903-", 10000, 206, 5903, 4096 },
            { "bytes=9999-", 10000, 206, 9999, 1 },
            { "bytes=0-9999", 10000, 206, 0, 10000 },
            { "bytes=-9000", 10000, 206, 1000, 9000 },
            { "bytes=10000-", 10000, 416, 0, 0 },
            { "bytes=0-,5-", 10000, 200, 0, 10000 },
            { "", 10000, 200, 0, 10000 },
        };
        for (size_t i = 0; i < sizeof(limited) / sizeof(limited[0]); i++) {
            const native_sdk_asset_range_t range = native_sdk_asset_range_resolve(limited[i].header, strlen(limited[i].header), 0, limited[i].size, 4096);
            if (range.status != limited[i].status || range.start != limited[i].start || range.length != limited[i].length) {
                fprintf(stderr, "limited %s: got %d %llu+%llu\n", limited[i].header, range.status, (unsigned long long)range.start, (unsigned long long)range.length);
                failures += 1;
            }
        }
        char value[NATIVE_SDK_ASSET_CONTENT_RANGE_MAX];
        native_sdk_asset_content_range(native_sdk_asset_range_resolve("bytes=0-", 8, 0, 10000, 4096), value);
        CHECK(strcmp(value, "bytes 0-4095/10000") == 0);
        const native_sdk_asset_range_t huge = native_sdk_asset_range_resolve("bytes=1-", 8, 0, UINT64_MAX, UINT64_MAX);
        CHECK(huge.status == 206 && huge.start == 1 && huge.length == UINT64_MAX - 1);
    }

    /* The header value is a counted slice, not a C string. */
    {
        const char header[] = "bytes=0-9XYZ";
        const native_sdk_asset_range_t range = native_sdk_asset_range_resolve(header, 9, 0, 1000, 0);
        CHECK(range.status == 206 && range.start == 0 && range.length == 10);
    }

    /* Content-Range at its longest fits the buffer. */
    {
        native_sdk_asset_range_t range = native_sdk_asset_range_resolve("bytes=18446744073709551613-", 27, 0, UINT64_MAX, 0);
        char value[NATIVE_SDK_ASSET_CONTENT_RANGE_MAX];
        CHECK(range.status == 206 && range.start == UINT64_MAX - 2 && range.length == 2);
        const size_t len = native_sdk_asset_content_range(range, value);
        CHECK(strcmp(value, "bytes 18446744073709551613-18446744073709551614/18446744073709551615") == 0);
        CHECK(len == strlen(value) && len + 1 <= NATIVE_SDK_ASSET_CONTENT_RANGE_MAX);
    }

    /* Reason phrases. */
    CHECK(strcmp(native_sdk_asset_range_reason(native_sdk_asset_range_resolve(NULL, 0, 0, 10, 0)), "OK") == 0);
    CHECK(strcmp(native_sdk_asset_range_reason(native_sdk_asset_range_resolve("bytes=0-1", 9, 0, 10, 0)), "Partial Content") == 0);
    CHECK(strcmp(native_sdk_asset_range_reason(native_sdk_asset_range_resolve("bytes=10-", 9, 0, 10, 0)), "Range Not Satisfiable") == 0);

    /* Content-Type: the extension without case; the last dot of the file
     * name only. */
#define MIME(path, type) CHECK(strcmp(native_sdk_asset_mime_type(path, strlen(path)), type) == 0)
    MIME("index.html", "text/html");
    MIME("INDEX.HTM", "text/html");
    MIME("app.mjs", "text/javascript");
    MIME("styles/site.CSS", "text/css");
    MIME("data.json", "application/json");
    MIME("img/logo.svg", "image/svg+xml");
    MIME("a.png", "image/png");
    MIME("a.jpg", "image/jpeg");
    MIME("a.JPEG", "image/jpeg");
    MIME("a.gif", "image/gif");
    MIME("a.webp", "image/webp");
    MIME("f.woff", "font/woff");
    MIME("f.woff2", "font/woff2");
    MIME("f.ttf", "font/ttf");
    MIME("f.otf", "font/otf");
    MIME("m.wasm", "application/wasm");
    MIME("media/clip.mp4", "application/octet-stream");
    MIME("README", "application/octet-stream");
    MIME("archive.tar.gz", "application/octet-stream");
    MIME("v1.2/README", "application/octet-stream");
    MIME("v1.2\\README", "application/octet-stream");
    MIME("dir.html/file", "application/octet-stream");
    MIME("trailing.", "application/octet-stream");
    MIME(".html", "text/html");
    MIME("a.htmlx", "application/octet-stream");
    MIME("a.ht", "application/octet-stream");
#undef MIME

    if (failures != 0) {
        fprintf(stderr, "%d asset range check(s) failed\n", failures);
        return 1;
    }
    puts("PASS: asset range answers");
    return 0;
}
