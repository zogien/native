//! Test root for the Windows launcher, installer helper and uninstaller.
//! The modules other than win32/main run on every host; the Windows-only
//! program entry is never analyzed here.

test {
    _ = @import("config.zig");
    _ = @import("switch.zig");
    _ = @import("set_aside.zig");
    _ = @import("win32.zig");
    _ = @import("machine.zig");
    _ = @import("release_check.zig");
    _ = @import("elevated_apply.zig");
    _ = @import("main.zig");
}
