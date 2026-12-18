const std = @import("std");
const platform_types = @import("../platform/types.zig");

pub const feed = @import("feed.zig");
pub const c_api = @import("c_api.zig");
pub const engine = @import("engine.zig");
/// The Windows backend for SDK-installed apps; analyzed only by Windows builds.
pub const windows = @import("windows.zig");
/// The macOS backend for app-driven updates; analyzed only by builds that
/// link the shared Cocoa updater.
pub const macos = @import("macos.zig");
/// The Linux backend for apps that run as an AppImage.
pub const linux = @import("linux.zig");

/// The desktop host a runner was built for.
pub const Host = enum { windows, macos_appkit, linux, other };

/// Points the app-driven updater at this installation; each runner calls
/// it once at startup. Windows installs, Linux apps, and macOS apps whose
/// manifest sets `updates.mode` to `app` get a backend; elsewhere the
/// updater reports why it cannot update. On Windows and Linux the app
/// drives updates whatever `mode` says, and only an install the SDK made
/// (the SDK installer's install, an AppImage) can update itself. App mode
/// on macOS also turns the host's own update UI off. Setting
/// NATIVE_SDK_UPDATES_FEED_URL replaces the manifest's feed URL to test an
/// update end to end, and may then name a loopback http:// server; the
/// manifest's Ed25519 keys stay the authority over what installs.
pub fn configureApp(comptime host: Host, app_info: *platform_types.AppInfo, environ_map: *std.process.Environ.Map) void {
    const override = environ_map.get("NATIVE_SDK_UPDATES_FEED_URL");
    const app_mode = app_info.update_mode == .app;
    const backend: ?engine.Backend = switch (host) {
        .windows => windows.backend(app_info.bundle_id),
        .macos_appkit => if (app_mode) macos.backend(app_info.bundle_id, app_info.version) else null,
        .linux => linux.backend(app_info.version, environ_map),
        .other => null,
    };
    engine.configure(.{
        .feed_url = override orelse app_info.update_feed_url,
        .public_keys = app_info.update_public_key,
        .channels = app_info.update_channels,
        .state_dir = app_info.update_state_dir,
        .bundle_id = app_info.bundle_id,
        .version = app_info.version,
        .target = feed.currentTarget(),
        .policy = .{ .allow_loopback_http = override != null },
        .backend = backend,
        .check_on_start = app_info.update_check_on_start,
    });
    if (host == .macos_appkit and app_mode) app_info.update_feed_url = "";
}

pub const Envelope = feed.Envelope;
pub const Release = feed.Release;
pub const VerifiedRelease = feed.VerifiedRelease;
pub const verifyEnvelope = feed.verifyEnvelope;
pub const releaseApplies = feed.releaseApplies;
pub const versionOrder = feed.versionOrder;
pub const archiveHashMatches = feed.archiveHashMatches;

test {
    _ = linux;
    _ = windows;
}

test "a Linux runner outside an AppImage reports not_installed, not platform" {
    var environ_map: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ_map.deinit();
    var app_info: platform_types.AppInfo = .{
        .bundle_id = "dev.example.linux",
        .version = "1.0.0",
        .update_feed_url = "https://example.com/{target}/native-update.json",
        .update_public_key = "11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=",
    };
    configureApp(.linux, &app_info, &environ_map);
    defer engine.configure(.{});
    var output: [engine.max_status_bytes]u8 = undefined;
    const status = engine.handleRequest(engine.request_prefix ++ "status", "", &output).bytes;
    if (feed.currentTarget() == null) {
        // This build has no release target to expand the feed URL with.
        try std.testing.expect(std.mem.endsWith(u8, status, "reason platform\n"));
    } else {
        try std.testing.expect(std.mem.endsWith(u8, status, "reason not_installed\n"));
    }
}
