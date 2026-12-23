const std = @import("std");
const runner = @import("runner");
const native_sdk = @import("native_sdk");

test "runtime ignores a caller credential grant without the manifest capability" {
    const Probe = struct {
        fn start(ctx: *anyopaque, runtime: *native_sdk.Runtime) !void {
            const enabled: *?bool = @ptrCast(@alignCast(ctx));
            enabled.* = runtime.options.credentials_enabled;
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var enabled: ?bool = null;
    var options = runner.manifestDefaults();
    options.app_data = &.{};
    options.credentials_enabled = true;
    try runner.runWithOptions(.{ .context = &enabled, .name = options.app_name, .start_fn = Probe.start }, options, .{
        .minimal = .{ .environ = std.testing.environ, .args = .{ .vector = &.{} } },
        .arena = &arena,
        .gpa = std.testing.allocator,
        .io = std.testing.io,
        .environ_map = &env,
        .preopens = .empty,
    });
    try std.testing.expectEqual(@as(?bool, false), enabled);
}

test "manifest defaults without child WebView policies retain app navigation" {
    const options = runner.manifestDefaults();
    try std.testing.expectEqual(0, options.security.webviews.len);
    try std.testing.expectEqual(2, options.security.navigation.allowed_origins.len);
    try std.testing.expectEqualStrings("zero://app", options.security.navigation.allowed_origins[0]);
    try std.testing.expectEqualStrings("zero://inline", options.security.navigation.allowed_origins[1]);
}
