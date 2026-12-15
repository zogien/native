//! Desktop frontend shell. Only these apps own a page launch queue.
//! Zig and TypeScript cores keep the channel source and its reply protocol.
const std = @import("std");
const sdk = @import("native_sdk");
const instance = sdk.single_instance;
const RunOptions = @import("root.zig").RunOptions;
const current_command = "native-sdk.app.currentLaunch";
const next_command = "native-sdk.app.nextLaunch";

pub const Frontend = struct {
    cold: ?[]const u8,
    launches: instance.PageLaunches,
    security: sdk.SecurityPolicy,
    handlers: [2]sdk.BridgeHandler = undefined,

    pub fn init(init_args: std.process.Init, options: RunOptions) !Frontend {
        const buffer = try init_args.arena.allocator().alloc(u8, instance.max_launch_bytes);
        return .{
            .cold = instance.currentLaunch(init_args.io, init_args.gpa, init_args.minimal.args, buffer),
            .launches = .{ .allocator = std.heap.page_allocator },
            .security = options.security,
        };
    }

    pub fn deinit(self: *Frontend) void {
        self.launches.deinit();
    }

    pub fn app(self: *Frontend, options: RunOptions) sdk.App {
        self.launches.attachPage();
        return .{
            .context = self,
            .name = options.app_name,
            .source = options.frontendSource(),
            .start_fn = start,
            .event_fn = event,
            .stop_fn = stop,
        };
    }

    pub fn bridge(self: *Frontend, policy: sdk.BridgePolicy) sdk.BridgeDispatcher {
        self.handlers = .{
            .{ .name = current_command, .context = self, .invoke_fn = invoke },
            .{ .name = next_command, .context = self, .invoke_fn = invoke },
        };
        return .{ .policy = policy, .registry = .{ .handlers = &self.handlers } };
    }

    fn from(context: *anyopaque) *Frontend {
        return @ptrCast(@alignCast(context));
    }

    fn start(context: *anyopaque, runtime: *sdk.Runtime) !void {
        from(context).launches.setWake(runtime, wake);
    }

    fn wake(context: *anyopaque) void {
        const runtime: *sdk.Runtime = @ptrCast(@alignCast(context));
        runtime.options.platform.services.wake() catch {};
    }

    fn event(context: *anyopaque, runtime: *sdk.Runtime, incoming: sdk.Event) !void {
        if (incoming == .effects_wake and from(context).launches.takeReady()) {
            // No payload on the broadcast path. A new document also pulls on
            // subscribe if the wake arrived before the bridge was installed.
            runtime.emitWindowEvent(1, "app:launch-ready", "null") catch {};
        }
    }

    fn stop(context: *anyopaque, _: *sdk.Runtime) !void {
        from(context).launches.setWake(null, null);
    }

    fn invoke(context: *anyopaque, call: sdk.bridge.Invocation, output: []u8) ![]const u8 {
        const self = from(context);
        // A bridge rule can restrict this further but never widen access.
        // Wildcard navigation alone cannot authorize a file-path read.
        if (call.source.window_id != 1 or !std.mem.eql(u8, call.source.webview_label, "main") or
            !sdk.security.hasPermission(self.security.permissions, sdk.security.permission_window))
            return error.PermissionDenied;
        for (self.security.navigation.allowed_origins) |origin| {
            if (origin.len > 0 and !std.mem.eql(u8, origin, "*") and std.mem.eql(u8, origin, call.source.origin)) break;
        } else return error.PermissionDenied;

        if (std.mem.eql(u8, call.request.command, current_command))
            return encode(output, .{ .id = 0, .bytes = self.cold orelse return error.LaunchTooLarge });
        const payload = call.request.payload;
        const ack = if (std.mem.eql(u8, payload, "null")) null else try std.fmt.parseInt(u64, payload, 10);
        return encode(output, self.launches.next(ack) orelse return "null");
    }

    // Even a record made entirely of control bytes fits the 1 MiB bridge
    // response. Base64 also preserves empty fields and trailing separators.
    fn encode(output: []u8, record: instance.PageLaunches.Record) ![]const u8 {
        const prefix = try std.fmt.bufPrint(output, "{{\"id\":{d},\"data\":\"", .{record.id});
        const encoder = std.base64.standard.Encoder;
        const end = prefix.len + encoder.calcSize(record.bytes.len);
        if (end + 2 > output.len) return error.NoSpaceLeft;
        _ = encoder.encode(output[prefix.len..end], record.bytes);
        @memcpy(output[end..][0..2], "\"}");
        return output[0 .. end + 2];
    }
};

test "page launch reads require a trusted main page even under permissive bridge rules" {
    const testing = std.testing;
    var shell: Frontend = .{
        .cold = "/tmp\x00\x00中文",
        .launches = .{ .allocator = testing.allocator },
        .security = .{ .permissions = &.{"window"}, .navigation = .{ .allowed_origins = &.{ "zero://app", "*" } } },
    };
    defer shell.deinit();
    const response = try testing.allocator.alloc(u8, sdk.bridge.max_response_bytes);
    defer testing.allocator.free(response);
    const request =
        \\{"id":"read","command":"native-sdk.app.currentLaunch","payload":null}
    ;
    const dispatcher = shell.bridge(.{ .enabled = true, .commands = &.{.{ .name = current_command }} });
    for ([_]sdk.bridge.Source{
        .{ .origin = "https://untrusted.example" },
        .{ .origin = "zero://app", .window_id = 2 },
        .{ .origin = "zero://app", .webview_label = "child" },
    }) |source| {
        try testing.expect(std.mem.indexOf(u8, dispatcher.dispatch(request, source, response), "PermissionDenied") != null);
    }
    const source: sdk.bridge.Source = .{ .origin = "zero://app" };
    try testing.expect(std.mem.indexOf(u8, dispatcher.dispatch(request, source, response), "\"ok\":true") != null);
    shell.security.permissions = &.{};
    try testing.expect(std.mem.indexOf(u8, dispatcher.dispatch(request, source, response), "PermissionDenied") != null);
}

test "only the trusted page can pull and acknowledge a full 256 KiB record" {
    const testing = std.testing;
    var shell: Frontend = .{
        .cold = null,
        .launches = .{ .allocator = testing.allocator },
        .security = .{ .permissions = &.{"window"}, .navigation = .{ .allowed_origins = &.{"zero://app"} } },
    };
    defer shell.deinit();
    shell.launches.attachPage();
    const bytes = try testing.allocator.alloc(u8, instance.max_launch_bytes);
    defer testing.allocator.free(bytes);
    @memset(bytes, 1);
    bytes[0] = 0;
    instance.deliverSystemOpen(bytes.ptr, bytes.len, 0);
    const output = try testing.allocator.alloc(u8, sdk.bridge.max_response_bytes);
    defer testing.allocator.free(output);
    const dispatcher = shell.bridge(.{ .enabled = true, .commands = &.{.{ .name = next_command }} });
    const pull =
        \\{"id":"read","command":"native-sdk.app.nextLaunch","payload":null}
    ;
    const ack =
        \\{"id":"ack","command":"native-sdk.app.nextLaunch","payload":1}
    ;
    const source: sdk.bridge.Source = .{ .origin = "zero://app" };
    const foreign: sdk.bridge.Source = .{ .origin = "https://untrusted.example" };
    try testing.expect(std.mem.indexOf(u8, dispatcher.dispatch(pull, foreign, output), "PermissionDenied") != null);
    try testing.expect(std.mem.indexOf(u8, dispatcher.dispatch(ack, foreign, output), "PermissionDenied") != null);
    const result = dispatcher.dispatch(pull, source, output);
    const marker = "\"data\":\"";
    const start = (std.mem.indexOf(u8, result, marker) orelse return error.MissingLaunchData) + marker.len;
    const end = std.mem.indexOfScalarPos(u8, result, start, '"') orelse return error.TruncatedLaunchData;
    try testing.expectEqual(std.base64.standard.Encoder.calcSize(bytes.len), end - start);
    _ = dispatcher.dispatch(ack, source, output);
    try testing.expect(shell.launches.next(null) == null);
}

test "unrelated effects wakes do not repeat launch-ready while the page has a backlog" {
    const testing = std.testing;
    const harness = try sdk.runtime.TestHarness().create(testing.allocator, .{});
    defer harness.destroy(testing.allocator);
    var shell: Frontend = .{
        .cold = null,
        .launches = .{ .allocator = testing.allocator },
        .security = .{},
    };
    defer shell.deinit();
    shell.launches.attachPage();
    const fields = "\x00/first";
    instance.deliverSystemOpen(fields.ptr, fields.len, 0);
    try Frontend.event(&shell, &harness.runtime, .effects_wake);
    try testing.expectEqualStrings("app:launch-ready", harness.null_platform.lastWindowEventName());
    try testing.expectEqual(1, harness.null_platform.windowEventCount());
    try Frontend.event(&shell, &harness.runtime, .effects_wake);
    try testing.expectEqual(1, harness.null_platform.windowEventCount());
    instance.deliverSystemOpen(fields.ptr, fields.len, 0);
    try Frontend.event(&shell, &harness.runtime, .effects_wake);
    try testing.expectEqual(2, harness.null_platform.windowEventCount());
}
