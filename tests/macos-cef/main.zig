const std = @import("std");
const sdk = @import("native_sdk");
const runner = @import("runner");

const origin = "http://127.0.0.1:5173";
const origins = [_][]const u8{ origin, "zero://app" };
const permissions = [_][]const u8{sdk.security.permission_window};

fn ping(_: *anyopaque, _: sdk.bridge.Invocation, _: []u8) anyerror![]const u8 {
    return "\"pong\"";
}

fn event(_: *anyopaque, _: *sdk.Runtime, value: sdk.Event) !void {
    if (value == .webview_download) {
        const item = value.webview_download;
        std.debug.print("download {d} {s} {t} {s} {s}\n", .{ item.id, item.label, item.state, item.url, item.path });
    }
}

pub fn main(init: std.process.Init) !void {
    var context: u8 = 0;
    const handlers = [_]sdk.BridgeHandler{.{ .name = "native.ping", .context = &context, .invoke_fn = ping }};
    try runner.runWithOptions(.{
        .name = "cef-check",
        .context = &context,
        .source = if (init.environ_map.get("CEF_CHECK_FILE") != null)
            sdk.WebViewSource.assets(.{ .root_path = "assets", .entry = "index.html" })
        else
            sdk.WebViewSource.url(origin ++ "/"),
        .event_fn = event,
    }, .{
        .app_name = "cef-check",
        .bundle_id = "dev.native-sdk.cef-check",
        .window_title = "Chromium page checks",
        .security = .{ .permissions = &permissions, .navigation = .{ .allowed_origins = &origins } },
        .builtin_bridge = .{ .enabled = true, .commands = &.{.{
            .name = "native-sdk.webview.create",
            .permissions = &permissions,
            .origins = &origins,
        }} },
        .bridge = .{
            .policy = .{ .enabled = true, .commands = &.{.{ .name = "native.ping", .origins = &origins }} },
            .registry = .{ .handlers = &handlers },
        },
    }, init);
}
