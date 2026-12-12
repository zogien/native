#ifndef NATIVE_SDK_ASSET_RANGE_H
#define NATIVE_SDK_ASSET_RANGE_H

/* How the WebView hosts answer a request for one app asset (zero://app on
 * WebKit, the https://native-sdk-app.localhost virtual origin on WebView2):
 * the status and byte range by RFC 9110's range rules, the Content-Range
 * value, and the Content-Type. Each host reads the request and the file
 * itself; this header holds the decisions so every host makes the same
 * ones.
 *
 * Range support is single-range:
 *  - no Range header, or one the server must or may ignore (another unit,
 *    a malformed range set, an If-Range the asset cannot match since it
 *    has no validators): 200 with the whole file;
 *  - one satisfiable range (bytes=a-b, bytes=a-, bytes=-n): 206 with that
 *    range, the end clamped to the file;
 *  - no satisfiable range (a first byte at or past the end, a
 *    zero-length suffix): 416, its Content-Range naming only the size
 *    ("bytes", an asterisk, a slash, the size);
 *  - an empty file with a satisfiable range (only bytes=-n, n > 0, is):
 *    200 with the empty file, since no 206 can name an empty range;
 *  - two or more ranges with at least one satisfiable: 200 with the whole
 *    file. RFC 9110 lets a server ignore Range; the client gets everything
 *    it asked for in one ordinary body instead of a multipart one, and
 *    media engines, the requests this exists for, ask for one range at a
 *    time.
 * Every answer also says Accept-Ranges: bytes. A HEAD request gets the
 * same status and headers with no body.
 *
 * A host whose engine reads a whole response before delivering any of it
 * (WebView2) passes an `open_limit`: an open-ended range (bytes=a-) longer
 * than that is answered with its first `open_limit` bytes, and the 206's
 * Content-Range says so. Media engines ask for bytes=a- and ask again from
 * where a piece ended, so a long video arrives in pieces instead of whole
 * before it can start. A bounded range (bytes=a-b, bytes=-n) is the length
 * the client chose and is always answered whole. */

#include <stddef.h>
#include <stdint.h>

typedef struct {
    int status;      /* 200, 206 or 416 */
    uint64_t start;  /* first byte of the body */
    uint64_t length; /* bytes in the body: the whole file for 200, none for 416 */
    uint64_t size;   /* the file's size */
} native_sdk_asset_range_t;

/* Longest Content-Range value plus its NUL: "bytes " and three 20-digit
 * numbers with their separators. */
#define NATIVE_SDK_ASSET_CONTENT_RANGE_MAX 72

static inline int native_sdk_asset_range_ows(char ch) {
    return ch == ' ' || ch == '\t';
}

/* 1*DIGIT at *at, saturating at UINT64_MAX (a first byte that large is
 * past any file; a last byte or suffix that large means "to the end"). */
static inline int native_sdk_asset_range_number(const char **at, const char *end, uint64_t *value) {
    const char *p = *at;
    uint64_t number = 0;
    if (p == end || *p < '0' || *p > '9') return 0;
    for (; p < end && *p >= '0' && *p <= '9'; p++) {
        const uint64_t digit = (uint64_t)(*p - '0');
        number = number > (UINT64_MAX - digit) / 10 ? UINT64_MAX : number * 10 + digit;
    }
    *at = p;
    *value = number;
    return 1;
}

typedef struct {
    int suffix;     /* bytes=-n: the last `last` bytes */
    int open_ended; /* bytes=a-: from `first` to the end */
    uint64_t first;
    uint64_t last;
} native_sdk_asset_range_spec_t;

/* One range-spec, without surrounding whitespace. 0 when it is not valid
 * syntax, including a last byte before the first. */
static inline int native_sdk_asset_range_spec(const char *p, const char *end, native_sdk_asset_range_spec_t *spec) {
    spec->suffix = 0;
    spec->open_ended = 0;
    spec->first = 0;
    spec->last = 0;
    if (p < end && *p == '-') {
        p++;
        if (!native_sdk_asset_range_number(&p, end, &spec->last) || p != end) return 0;
        spec->suffix = 1;
        return 1;
    }
    if (!native_sdk_asset_range_number(&p, end, &spec->first)) return 0;
    if (p == end || *p != '-') return 0;
    p++;
    if (p == end) {
        spec->open_ended = 1;
        return 1;
    }
    if (!native_sdk_asset_range_number(&p, end, &spec->last) || p != end) return 0;
    return spec->last >= spec->first;
}

static inline int native_sdk_asset_range_satisfiable(native_sdk_asset_range_spec_t spec, uint64_t size) {
    return spec.suffix ? spec.last > 0 : spec.first < size;
}

/* The answer for a file of `size` bytes. `range` is the Range header's
 * value (NULL or empty when the request has none); `has_if_range` is
 * whether the request carries If-Range; `open_limit` is the most an
 * open-ended range gets, or 0 for no limit. */
static inline native_sdk_asset_range_t native_sdk_asset_range_resolve(const char *range, size_t range_len, int has_if_range, uint64_t size, uint64_t open_limit) {
    native_sdk_asset_range_t whole = { 200, 0, size, size };
    if (!range || range_len == 0 || has_if_range) return whole;
    const char *p = range;
    const char *end = range + range_len;
    while (p < end && native_sdk_asset_range_ows(*p)) p++;
    while (end > p && native_sdk_asset_range_ows(end[-1])) end--;
    static const char unit[] = "bytes=";
    if ((size_t)(end - p) < sizeof(unit) - 1) return whole;
    for (size_t i = 0; i < sizeof(unit) - 1; i++) {
        char ch = p[i];
        if (ch >= 'A' && ch <= 'Z') ch = (char)(ch - 'A' + 'a');
        if (ch != unit[i]) return whole;
    }
    p += sizeof(unit) - 1;

    size_t count = 0;
    int any_satisfiable = 0;
    native_sdk_asset_range_spec_t first = { 0, 0, 0, 0 };
    for (;;) {
        const char *comma = p;
        while (comma < end && *comma != ',') comma++;
        const char *a = p;
        const char *b = comma;
        while (a < b && native_sdk_asset_range_ows(*a)) a++;
        while (b > a && native_sdk_asset_range_ows(b[-1])) b--;
        /* A list may carry empty elements ("bytes=0-1,,5-"). */
        if (a < b) {
            native_sdk_asset_range_spec_t spec;
            if (!native_sdk_asset_range_spec(a, b, &spec)) return whole;
            if (count == 0) first = spec;
            count++;
            if (native_sdk_asset_range_satisfiable(spec, size)) any_satisfiable = 1;
        }
        if (comma == end) break;
        p = comma + 1;
    }
    if (count == 0) return whole;
    if (!any_satisfiable) {
        native_sdk_asset_range_t unsatisfiable = { 416, 0, 0, size };
        return unsatisfiable;
    }
    if (count > 1 || size == 0) return whole;

    uint64_t start = 0;
    uint64_t last = size - 1;
    if (first.suffix) {
        start = first.last >= size ? 0 : size - first.last;
    } else {
        start = first.first;
        if (!first.open_ended && first.last < last) last = first.last;
        if (first.open_ended && open_limit > 0 && last - start >= open_limit) last = start + open_limit - 1;
    }
    native_sdk_asset_range_t partial = { 206, start, last - start + 1, size };
    return partial;
}

/* Decimal digits of `value` at `out` (at most 20), not terminated. */
static inline size_t native_sdk_asset_decimal(char *out, uint64_t value) {
    char digits[20];
    size_t count = 0;
    do {
        digits[count++] = (char)('0' + value % 10);
        value /= 10;
    } while (value != 0);
    for (size_t i = 0; i < count; i++) out[i] = digits[count - 1 - i];
    return count;
}

/* The Content-Range value of a 206 or 416 answer, NUL-terminated in `out`
 * (NATIVE_SDK_ASSET_CONTENT_RANGE_MAX bytes); its length, or 0 (and an
 * empty string) for a 200, which carries none. */
static inline size_t native_sdk_asset_content_range(native_sdk_asset_range_t range, char *out) {
    size_t n = 0;
    if (range.status != 206 && range.status != 416) {
        out[0] = '\0';
        return 0;
    }
    static const char prefix[] = "bytes ";
    for (size_t i = 0; i < sizeof(prefix) - 1; i++) out[n++] = prefix[i];
    if (range.status == 416) {
        out[n++] = '*';
    } else {
        n += native_sdk_asset_decimal(out + n, range.start);
        out[n++] = '-';
        n += native_sdk_asset_decimal(out + n, range.start + range.length - 1);
    }
    out[n++] = '/';
    n += native_sdk_asset_decimal(out + n, range.size);
    out[n] = '\0';
    return n;
}

/* The reason phrase that goes with an answer's status. */
static inline const char *native_sdk_asset_range_reason(native_sdk_asset_range_t range) {
    return range.status == 206 ? "Partial Content" : range.status == 416 ? "Range Not Satisfiable" : "OK";
}

/* Content-Type by the file name's extension, compared without case; an
 * extension not listed is application/octet-stream. Media files are among
 * those: WebView2 and WKWebView read the container from the bytes, and a
 * WAV or MP4 served that way plays and seeks in both. */
static inline const char *native_sdk_asset_mime_type(const char *path, size_t path_len) {
    static const struct {
        const char *extension;
        const char *type;
    } types[] = {
        { "html", "text/html" },
        { "htm", "text/html" },
        { "js", "text/javascript" },
        { "mjs", "text/javascript" },
        { "css", "text/css" },
        { "json", "application/json" },
        { "svg", "image/svg+xml" },
        { "png", "image/png" },
        { "jpg", "image/jpeg" },
        { "jpeg", "image/jpeg" },
        { "gif", "image/gif" },
        { "webp", "image/webp" },
        { "woff", "font/woff" },
        { "woff2", "font/woff2" },
        { "ttf", "font/ttf" },
        { "otf", "font/otf" },
        { "wasm", "application/wasm" },
    };
    size_t dot = path_len;
    for (size_t i = path_len; i > 0; i--) {
        const char ch = path[i - 1];
        if (ch == '/' || ch == '\\') break;
        if (ch == '.') {
            dot = i - 1;
            break;
        }
    }
    if (dot == path_len) return "application/octet-stream";
    const char *extension = path + dot + 1;
    const size_t extension_len = path_len - dot - 1;
    for (size_t t = 0; t < sizeof(types) / sizeof(types[0]); t++) {
        const char *candidate = types[t].extension;
        size_t i = 0;
        for (; i < extension_len && candidate[i] != '\0'; i++) {
            char ch = extension[i];
            if (ch >= 'A' && ch <= 'Z') ch = (char)(ch - 'A' + 'a');
            if (ch != candidate[i]) break;
        }
        if (i == extension_len && candidate[i] == '\0') return types[t].type;
    }
    return "application/octet-stream";
}

#endif
