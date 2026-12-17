#pragma once

// Chromium can wait for CoreAudio before asking the browser process for
// media permission. Reject known denials before that device probe. This is
// only a fast path: the browser process independently checks every grant.
// Alloy can grant location without a working provider. Keep the native
// timeout/error callbacks and supply a finite default for one-shot queries.
static const char kNativeSdkCefPageLimits[] = R"JS(
(function(cameraDenied, microphoneDenied) {
    const devices = navigator.mediaDevices;
    if (devices && (cameraDenied || microphoneDenied)) {
        const capture = devices.getUserMedia;
        devices.getUserMedia = function(constraints) {
            if (constraints && ((cameraDenied && constraints.video) || (microphoneDenied && constraints.audio))) {
                return Promise.reject(new DOMException('Permission denied', 'NotAllowedError'));
            }
            return capture.apply(this, arguments);
        };
    }
    const location = navigator.geolocation;
    if (location) {
        const get = location.getCurrentPosition;
        location.getCurrentPosition = function(success, error, options) {
            if (options && options.timeout !== undefined) return get.apply(this, arguments);
            return get.call(this, success, error, {
                timeout: 10000,
                maximumAge: options?.maximumAge,
                enableHighAccuracy: options?.enableHighAccuracy
            });
        };
    }
})
)JS";
