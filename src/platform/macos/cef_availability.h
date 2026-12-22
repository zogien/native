#pragma once

// The CEF build finds Zig 0.16's AvailabilityInternal.h before the SDK's.
// It lacks the anyappleos macros used by the macOS 27.3 SDK. Include this
// file first so even transitive framework imports see the definitions.
// Remove this shim once Zig's bundled headers support anyappleos.
#include <Availability.h>

#ifndef __API_AVAILABLE_PLATFORM_anyappleos
#define __API_AVAILABLE_PLATFORM_anyappleos(x) anyAppleOS,introduced=x
#endif
#ifndef __API_DEPRECATED_PLATFORM_anyappleos
#define __API_DEPRECATED_PLATFORM_anyappleos(x,y) anyAppleOS,introduced=x,deprecated=y
#endif
#ifndef __API_UNAVAILABLE_PLATFORM_anyappleos
#define __API_UNAVAILABLE_PLATFORM_anyappleos anyAppleOS,unavailable
#endif
