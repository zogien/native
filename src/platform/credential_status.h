#ifndef NATIVE_SDK_CREDENTIAL_STATUS_H
#define NATIVE_SDK_CREDENTIAL_STATUS_H

#include <stdint.h>

/* Zero-initialized by the Zig caller. A GError can have code zero, so
 * the presence of its interned domain identifies a Linux error. */
typedef struct {
    int64_t code;
    const char *domain;
} native_sdk_credential_status_t;

#endif
