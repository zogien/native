const platform = @import("native_sdk").platform;

test "concurrent image decode matches the calling thread" {
    switch (@import("builtin").os.tag) {
        .macos => try platform.macos.testConcurrentImageDecode(),
        .linux => try platform.linux.testConcurrentImageDecode(),
        .windows => try platform.windows.testConcurrentImageDecode(),
        else => unreachable,
    }
}
