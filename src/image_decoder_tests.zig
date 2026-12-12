const platform = @import("native_sdk").platform;

test "concurrent image decode matches the calling thread" {
    switch (@import("builtin").os.tag) {
        .macos => try platform.macos.testConcurrentImageDecode(),
        .linux => try platform.linux.testConcurrentImageDecode(),
        .windows => try platform.windows.testConcurrentImageDecode(),
        else => unreachable,
    }
}

test "image decode turns EXIF orientations upright" {
    switch (@import("builtin").os.tag) {
        .macos => try platform.macos.testImageExifOrientation(),
        .linux => try platform.linux.testImageExifOrientation(),
        .windows => try platform.windows.testImageExifOrientation(),
        else => unreachable,
    }
}
