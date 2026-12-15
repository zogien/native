const std = @import("std");
const runner = @import("runner");
const native_sdk = @import("native_sdk");

pub const panic = std.debug.FullPanic(native_sdk.debug.capturePanic);

pub fn main(init: std.process.Init) !void {
    var options = try runner.manifestOptions(init);
    // Customize options here before Frontend.init copies the security policy.
    var frontend = try runner.Frontend.init(init, options);
    defer frontend.deinit();
    options.bridge = frontend.bridge(options.builtin_bridge);
    try runner.runWithOptions(frontend.app(options), options, init);
}

test "production source points at Svelte build output" {
    const source = runner.manifestDefaults().frontendSource();
    try std.testing.expectEqual(native_sdk.WebViewSourceKind.assets, source.kind);
    try std.testing.expectEqualStrings("frontend/dist", source.asset_options.?.root_path);
}
