// Shared by the app-side verifier and the installer's private archive copy.
// The digest and byte count come from the verified release in memory.
#pragma once
#include <CommonCrypto/CommonDigest.h>
#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

typedef enum {
    NativeUpdateArchiveOK, NativeUpdateArchiveDisk, NativeUpdateArchiveSize, NativeUpdateArchiveDigest
} NativeUpdateArchiveResult;

static inline int NativeUpdateDirectory(const char *canonicalPath) {
    return open(canonicalPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY);
}

// work is -1 for verification only, otherwise a descriptor to a fresh private directory.
static inline NativeUpdateArchiveResult NativeUpdateReadArchive(const char *path, uint64_t expected,
                                                               const char digest[64], int work) {
    int source = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (source < 0) return NativeUpdateArchiveDisk;
    NativeUpdateArchiveResult result = NativeUpdateArchiveDisk;
    struct stat st;
    int dest = -1;
    if (fstat(source, &st) || !S_ISREG(st.st_mode)) goto done;
    if (st.st_size < 0 || (uint64_t)st.st_size != expected) {
        result = NativeUpdateArchiveSize;
        goto done;
    }
    if (work >= 0) {
        dest = openat(work, "release.zip", O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
        if (dest < 0) goto done;
    }
    CC_SHA256_CTX hash;
    CC_SHA256_Init(&hash);
    unsigned char buffer[65536], sum[CC_SHA256_DIGEST_LENGTH];
    uint64_t left = expected;
    for (;;) {
        // Probe for one extra byte even if the file grows after fstat.
        size_t limit = left < sizeof(buffer) ? (size_t)left + 1 : sizeof(buffer);
        ssize_t n = read(source, buffer, limit);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) goto done;
        if ((uint64_t)n > left || (!n && left)) {
            result = NativeUpdateArchiveSize;
            goto done;
        }
        if (!n) break;
        CC_SHA256_Update(&hash, buffer, (CC_LONG)n);
        left -= (size_t)n;
        for (ssize_t off = 0; dest >= 0 && off < n;) {
            ssize_t wrote = write(dest, buffer + off, n - off);
            if (wrote < 0 && errno == EINTR) continue;
            if (wrote <= 0) goto done;
            off += wrote;
        }
    }
    CC_SHA256_Final(sum, &hash);
    const char hex[] = "0123456789abcdef";
    result = NativeUpdateArchiveOK;
    for (size_t i = 0; i < sizeof(sum); i++) {
        if (digest[2*i] != hex[sum[i] >> 4] || digest[2*i+1] != hex[sum[i] & 15]) {
            result = NativeUpdateArchiveDigest;
            break;
        }
    }
done:
    close(source);
    if (dest >= 0) {
        if (close(dest) != 0) result = NativeUpdateArchiveDisk;
        if (result != NativeUpdateArchiveOK) unlinkat(work, "release.zip", 0);
    }
    return result;
}
