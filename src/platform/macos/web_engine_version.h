#ifndef NATIVE_SDK_MACOS_WEB_ENGINE_VERSION_H
#define NATIVE_SDK_MACOS_WEB_ENGINE_VERSION_H

/* The version text both macOS hosts report for
 * native_sdk_appkit_web_engine_version (see web_engine_info_fn in
 * src/platform/types.zig). Plain C over the values each host reads, so
 * webview_engine_version_test.m checks the formats without an engine. */

#include <stdio.h>
#include <string.h>

/* WebKit.framework's version: its CFBundleVersion ("22625.1.29.11.28"),
 * whose first component is CFBundleShortVersionString ("22625"). A build
 * string that does not extend the short version is reported after it,
 * "22625 (build)"; either alone is reported as is. Returns the length
 * written, 0 when neither is known or the buffer is too small. */
static size_t native_sdk_format_webkit_version(const char *short_version, const char *build, char *buffer, size_t capacity) {
    const char *shortText = short_version ? short_version : "";
    const char *buildText = build ? build : "";
    const size_t shortLen = strlen(shortText);
    int written;
    if (buildText[0] != '\0' && (shortLen == 0 || strcmp(buildText, shortText) == 0 ||
                                 (strncmp(buildText, shortText, shortLen) == 0 && buildText[shortLen] == '.'))) {
        written = snprintf(buffer, capacity, "%s", buildText);
    } else if (buildText[0] != '\0') {
        written = snprintf(buffer, capacity, "%s (%s)", shortText, buildText);
    } else if (shortLen > 0) {
        written = snprintf(buffer, capacity, "%s", shortText);
    } else {
        return 0;
    }
    if (written < 0 || (size_t)written >= capacity) return 0;
    return (size_t)written;
}

/* Chromium's version, then CEF's: "144.0.7559.59 (CEF 144.0.6)", from
 * cef_version_info entries 4-7 and 0-2. Returns the length written, 0
 * when the Chromium version is unknown or the buffer is too small. */
static size_t native_sdk_format_chromium_version(const int chrome[4], const int cef[3], char *buffer, size_t capacity) {
    if (chrome[0] <= 0) return 0;
    const int written = snprintf(buffer, capacity, "%d.%d.%d.%d (CEF %d.%d.%d)", chrome[0], chrome[1], chrome[2], chrome[3], cef[0], cef[1], cef[2]);
    if (written < 0 || (size_t)written >= capacity) return 0;
    return (size_t)written;
}

#endif
