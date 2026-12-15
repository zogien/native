const std = @import("std");
const runner = @import("runner");
const native_sdk = @import("native_sdk");

pub const panic = std.debug.FullPanic(native_sdk.debug.capturePanic);

pub fn main(init: std.process.Init) !void {
    var options = try runner.manifestOptions(init);
    try runner.runWithOptions(.{
        .context = &options,
        .name = options.app_name,
        .source = options.frontendSource(),
    }, options, init);
}

test "production source points at Svelte build output" {
    const source = runner.manifestDefaults().frontendSource();
    try std.testing.expectEqual(native_sdk.WebViewSourceKind.assets, source.kind);
    try std.testing.expectEqualStrings("frontend/dist", source.asset_options.?.root_path);
}
