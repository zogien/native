//! Desktop-notification effect coverage: `fx.showNotification` reaches
//! the existing platform notification service on the loop thread, rejects
//! malformed input before dispatch, and stays inert under fake execution
//! and session replay so tests/replays never produce user-visible alerts.

const std = @import("std");
const platform = @import("../platform/root.zig");
const effects_mod = @import("effects.zig");

const Msg = enum { unused };
const TestEffects = effects_mod.Effects(Msg);

test "notification effect delivers validated fields to the platform service" {
    var null_platform = platform.NullPlatform.init(.{});
    defer null_platform.deinit();
    var host = null_platform.platform();
    var fx = TestEffects.init(std.testing.allocator);
    defer fx.deinit();
    fx.bindServices(&host.services);

    fx.showNotification(.{
        .id = "build-status",
        .title = "Build finished",
        .subtitle = "native-sdk",
        .body = "All checks passed.",
        .action_label = "Open",
        .action_command = "build.open",
    });

    try std.testing.expectEqual(@as(usize, 1), null_platform.notificationCount());
    try std.testing.expectEqualStrings("Build finished", null_platform.lastNotificationTitle());
    try std.testing.expectEqualStrings("native-sdk", null_platform.lastNotificationSubtitle());
    try std.testing.expectEqualStrings("All checks passed.", null_platform.lastNotificationBody());
    try std.testing.expectEqualStrings("build-status", null_platform.lastNotificationId());
    try std.testing.expectEqualStrings("Open", null_platform.lastNotificationActionLabel());
    try std.testing.expectEqualStrings("build.open", null_platform.lastNotificationActionCommand());
}

test "notification effect rejects malformed and over-bound requests" {
    var null_platform = platform.NullPlatform.init(.{});
    var host = null_platform.platform();
    var fx = TestEffects.init(std.testing.allocator);
    defer fx.deinit();
    fx.bindServices(&host.services);

    const long_title = [_]u8{'x'} ** (platform.max_notification_title_bytes + 1);
    const long_id = [_]u8{'x'} ** (platform.max_notification_id_bytes + 1);
    fx.showNotification(.{ .title = "" });
    fx.showNotification(.{ .title = "bad\x00title" });
    fx.showNotification(.{ .title = &long_title });
    fx.showNotification(.{ .id = &long_id, .title = "Bad id" });
    fx.showNotification(.{ .title = "Missing command", .action_label = "Open" });
    fx.showNotification(.{ .title = "Missing label", .action_command = "build.open" });
    fx.showNotification(.{ .title = "Invalid command", .action_label = "Open", .action_command = "../open" });
    const long_command = [_]u8{'x'} ** (platform.max_notification_activation_command_bytes + 1);
    fx.showNotification(.{ .title = "Invalid activation", .activation_command = "../open" });
    fx.showNotification(.{ .title = "Long activation", .activation_command = &long_command });
    fx.showNotification(.{ .title = "Valid action, invalid activation", .action_label = "Open", .action_command = "build.open", .activation_command = "bad\x00command" });

    try std.testing.expectEqual(@as(usize, 0), null_platform.notificationCount());
}

test "notification effect delivers an activation command without an action button" {
    var null_platform = platform.NullPlatform.init(.{});
    defer null_platform.deinit();
    var host = null_platform.platform();
    var fx = TestEffects.init(std.testing.allocator);
    defer fx.deinit();
    fx.bindServices(&host.services);

    fx.showNotification(.{ .id = "inbox", .title = "New message", .activation_command = "inbox.open" });

    try std.testing.expectEqual(@as(usize, 1), null_platform.notificationCount());
    try std.testing.expectEqualStrings("inbox.open", null_platform.lastNotificationActivationCommand());
    try std.testing.expectEqualStrings("", null_platform.lastNotificationActionLabel());
    try std.testing.expectEqualStrings("inbox.open", null_platform.activateNotification("inbox", .body).?.notification_command.name);
}

test "notification traces distinguish rejection from host failure and stay silent on success, fake and replay" {
    const Capture = struct {
        count: usize = 0,
        name: []const u8 = "",
        err: ?anyerror = null,

        fn write(context: *anyopaque, name: []const u8, err: anyerror) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.* = .{ .count = self.count + 1, .name = name, .err = err };
        }

        fn expect(self: @This(), count: usize, name: []const u8, err: anyerror) !void {
            try std.testing.expectEqual(count, self.count);
            try std.testing.expectEqualStrings(name, self.name);
            try std.testing.expectEqual(err, self.err.?);
        }

        fn refuse(_: ?*anyopaque, _: platform.NotificationOptions) anyerror!void {
            return error.NotificationDenied;
        }
    };
    var capture: Capture = .{};
    var null_platform = platform.NullPlatform.init(.{});
    defer null_platform.deinit();
    var host = null_platform.platform();
    var fx = TestEffects.init(std.testing.allocator);
    defer fx.deinit();
    fx.error_trace = .{ .context = &capture, .write_fn = Capture.write };

    fx.showNotification(.{ .title = "No host" });
    try capture.expect(1, "notification.rejected", error.UnsupportedService);

    fx.bindServices(&host.services);
    const long_title = [_]u8{'x'} ** (platform.max_notification_title_bytes + 1);
    fx.showNotification(.{ .title = &long_title });
    try capture.expect(2, "notification.rejected", error.NotificationFieldTooLarge);
    try std.testing.expectEqual(@as(usize, 0), null_platform.notificationCount());

    const submit = host.services.show_notification_fn;
    host.services.show_notification_fn = null;
    fx.showNotification(.{ .title = "Missing service" });
    try capture.expect(3, "notification.rejected", error.UnsupportedService);
    host.services.show_notification_fn = Capture.refuse;
    fx.showNotification(.{ .title = "Host refused" });
    try capture.expect(4, "notification.failed", error.NotificationDenied);
    host.services.show_notification_fn = submit;

    fx.showNotification(.{ .title = "Accepted" });
    try std.testing.expectEqual(@as(usize, 1), null_platform.notificationCount());
    fx.executor = .fake;
    fx.showNotification(.{ .title = "Fake" });
    fx.showNotification(.{ .title = "" });
    fx.armReplay();
    fx.showNotification(.{ .title = "Replay" });
    fx.showNotification(.{ .title = "" });
    try std.testing.expectEqual(@as(usize, 4), capture.count);
    try std.testing.expectEqual(@as(usize, 1), null_platform.notificationCount());
}
