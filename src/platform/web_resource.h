#ifndef NATIVE_SDK_WEB_RESOURCE_H
#define NATIVE_SDK_WEB_RESOURCE_H

#include <stdint.h>
#include <string.h>

/* Shared with app_runner/web_resource.zig. All strings are borrowed UTF-8.
 * begin takes ownership of one native task reference. finish releases it
 * on the UI thread, including on cancellation (a NULL reply). Only post
 * may run off-thread. It must enqueue, never call deliver inline. */
typedef struct {
    const char *name;
    const char *value;
} native_sdk_resource_header_t;

typedef struct {
    uint64_t window_id;
    const char *label;
    const char *method;
    const char *path_query;
    const native_sdk_resource_header_t *headers;
    size_t count;
} native_sdk_resource_request_t;

typedef struct {
    const char *path;
    const char *type;
    const native_sdk_resource_header_t *headers;
    size_t count;
    int status;
} native_sdk_resource_reply_t;

typedef void (*native_sdk_resource_deliver_fn)(uint64_t);
typedef int (*native_sdk_resource_post_fn)(void *, uint64_t, native_sdk_resource_deliver_fn);
typedef void (*native_sdk_resource_finish_fn)(void *, void *, const native_sdk_resource_reply_t *);
typedef struct native_sdk_resource_router {
    const char *prefix;
    size_t length;
    void (*begin)(const struct native_sdk_resource_router *, void *view, void *task,
                  const native_sdk_resource_request_t *, native_sdk_resource_post_fn, native_sdk_resource_finish_fn);
    /* NULL view and task cancel the entire registration. */
    void (*cancel)(const struct native_sdk_resource_router *, void *view, void *task);
    native_sdk_resource_deliver_fn deliver;
} native_sdk_resource_router_t;

/* Match the serialized URL path before decoding or resolving asset names.
 * An origin must end at the slash, never at a port, userinfo or suffix. */
static inline const char *native_sdk_resource_path(const native_sdk_resource_router_t *router, const char *uri, const char *origin) {
    if (!router || !uri || !origin || !*origin) return NULL;
    size_t n = strlen(origin);
    while (n && origin[n - 1] == '/') --n;
    if (!n || strncmp(uri, origin, n) != 0 || strncmp(uri + n, router->prefix, router->length) != 0) return NULL;
    return uri + n;
}

#ifdef __cplusplus
extern "C"
#endif
void native_sdk_set_web_resource(void *host, const native_sdk_resource_router_t *router);
#endif
