const std = @import("std");
const cef = @import("cef.zig");

pub const sdk_floor = "11.0";
pub const chromium_floor = cef.macos_minimum_version;

pub const Settings = struct {
    macos: ?[]const u8 = null,
    windows: ?[]const u8 = null,
    linux: ?[]const u8 = null,
    ios: ?[]const u8 = null,
    android: ?[]const u8 = null,

    pub fn declaration(self: Settings) Error!?[]const u8 {
        if (self.windows != null) return error.WindowsMinimum;
        if (self.linux != null) return error.LinuxMinimum;
        if (self.ios != null) return error.IosMinimum;
        if (self.android != null) return error.AndroidMinimum;
        return self.macos;
    }
};

pub const Error = error{ InvalidVersion, BelowSdkFloor, BelowChromiumFloor, WindowsMinimum, LinuxMinimum, IosMinimum, AndroidMinimum };

pub fn message(err: Error) []const u8 {
    return switch (err) {
        error.InvalidVersion => "minimum_os_version.macos must be a numeric major.minor or major.minor.patch version representable in Mach-O",
        error.BelowSdkFloor => "the SDK requires macOS " ++ sdk_floor ++ " or later",
        error.BelowChromiumFloor => "the Chromium engine requires macOS " ++ chromium_floor ++ " or later",
        error.WindowsMinimum => "minimum_os_version.windows is unsupported. Use installer.webview2_min_version for the WebView2 runtime",
        error.LinuxMinimum => "minimum_os_version.linux is unsupported. Build on the oldest target Linux distribution",
        error.IosMinimum => "minimum_os_version.ios is not supported yet",
        error.AndroidMinimum => "minimum_os_version.android is not supported yet",
    };
}

pub const Resolved = struct {
    version: std.SemanticVersion,
    has_patch: bool,
    source: []const u8,

    pub fn format(self: Resolved, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{d}.{d}", .{ self.version.major, self.version.minor });
        if (self.has_patch) try writer.print(".{d}", .{self.version.patch});
    }
};

pub fn resolve(declared: ?[]const u8, chromium: bool) Error!Resolved {
    const floor = if (chromium) chromium_floor else sdk_floor;
    const text = declared orelse floor;
    const version = std.Target.Query.parseVersion(text) catch return error.InvalidVersion;
    var parts = std.mem.splitScalar(u8, text, '.');
    while (parts.next()) |part| {
        if (part.len == 0 or (part.len > 1 and part[0] == '0')) return error.InvalidVersion;
        for (part) |c| if (!std.ascii.isDigit(c)) return error.InvalidVersion;
    }
    if (version.major > 65535 or version.minor > 255 or version.patch > 255) return error.InvalidVersion;
    if (version.order(std.Target.Query.parseVersion(floor) catch unreachable) == .lt)
        return if (chromium) error.BelowChromiumFloor else error.BelowSdkFloor;
    return .{
        .version = version,
        .has_patch = std.mem.count(u8, text, ".") == 2,
        .source = if (declared != null) "manifest declaration" else if (chromium) "Chromium engine" else "SDK floor",
    };
}
