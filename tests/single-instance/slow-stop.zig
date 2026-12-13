// Exercise the actual runtime stop hook while the process still owns its data.
const std = @import("std");
const sdk = @import("native_sdk");
const runner = @import("runner");

const Effects = sdk.Effects(union(enum) { launch: sdk.EffectChannelEvent });

const Probe = struct {
    fx: *Effects,
    io: std.Io,
    launch: []const u8,
    log: []const u8,
    delay: i64,
    attach_delay: i64,
    receipt: ?[]const u8,
    token_log: ?[]const u8,

    fn scene(_: *anyopaque) !sdk.ShellConfig {
        // The probe only needs a native window and the host event loop.
        return .{ .windows = &.{.{ .label = "main" }} };
    }

    fn start(context: *anyopaque, runtime: *sdk.Runtime) !void {
        const self: *Probe = @ptrCast(@alignCast(context));
        self.fx.bindServices(&runtime.options.platform.services);
        if (self.attach_delay != 0) {
            // Start the delay from a live event loop on both GTK and AppKit.
            try runtime.options.platform.services.startTimer(2, 100 * std.time.ns_per_ms, false);
            return;
        }
        try self.subscribe();
        if (self.delay != 0) try runtime.options.platform.services.startTimer(1, 100 * std.time.ns_per_ms, false);
    }

    fn subscribe(self: *Probe) !void {
        const handle = self.fx.openChannel(.{ .key = 1, .on_event = Effects.channelMsg(.launch) });
        const source = self.fx.startChannelSource(1, handle, "native-sdk.app.launches", if (self.receipt != null) "confirm" else "");
        if (source.state != .started) return error.LaunchSourceFailed;
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = self.log, .data = self.launch });
    }

    fn event(context: *anyopaque, runtime: *sdk.Runtime, value: sdk.Event) !void {
        const self: *Probe = @ptrCast(@alignCast(context));
        switch (value) {
            .timer => |timer| switch (timer.id) {
                1 => try runtime.quitApp(),
                2 => {
                    try runtime.options.platform.services.startTimer(3, @as(u64, @intCast(self.attach_delay)) * std.time.ns_per_ms, false);
                    try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = self.log, .data = "ready" });
                },
                3 => {
                    try self.subscribe();
                    try runtime.options.platform.services.startTimer(4, 500 * std.time.ns_per_ms, false);
                },
                4 => {
                    try self.recordLaunch();
                    try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = self.log, .data = "settled" });
                },
                else => {},
            },
            .effects_wake => try self.recordLaunch(),
            else => {},
        }
    }

    fn recordLaunch(self: *Probe) !void {
        const path = self.receipt orelse return;
        while (self.fx.takeMsg()) |msg| {
            const record = try sdk.single_instance.parseLaunch(msg.launch.bytes, true);
            try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = msg.launch.bytes });
            if (self.token_log) |log| {
                const token = sdk.single_instance.takeActivationToken();
                defer if (token) |present| present.deinit();
                try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = log, .data = if (token) |present| present.bytes else "" });
            }
            try std.Io.sleep(self.io, .fromMilliseconds(300), .awake);
            _ = sdk.single_instance.launchReply(record.token, true, "");
        }
    }

    fn stop(context: *anyopaque, _: *sdk.Runtime) !void {
        const self: *Probe = @ptrCast(@alignCast(context));
        self.fx.deinit();
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = self.log, .data = "stopping" });
        try std.Io.sleep(self.io, .fromMilliseconds(self.delay), .awake);
    }
};

pub fn main(init: std.process.Init) !void {
    var cwd: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.cwd().realPathFile(init.io, ".", &cwd);
    const record = try init.gpa.alloc(u8, sdk.single_instance.max_launch_bytes);
    defer init.gpa.free(record);
    var writer = sdk.single_instance.LaunchWriter.init(record, cwd[0..n]);
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.next();
    while (args.next()) |arg| writer.addArgument(arg);
    const fx = try init.gpa.create(Effects);
    defer init.gpa.destroy(fx);
    fx.* = Effects.init(init.gpa);
    defer fx.deinit();
    var probe: Probe = .{
        .fx = fx,
        .launch = writer.bytes() orelse return error.LaunchTooLarge,
        .io = init.io,
        .log = init.environ_map.get("LAUNCH_PROBE_LOG").?,
        .attach_delay = try std.fmt.parseInt(i64, init.environ_map.get("LAUNCH_ATTACH_DELAY_MS") orelse "0", 10),
        .receipt = init.environ_map.get("LAUNCH_RECEIPT"),
        .token_log = init.environ_map.get("LAUNCH_ACTIVATION_LOG"),
        .delay = try std.fmt.parseInt(i64, init.environ_map.get("STOP_DELAY_MS") orelse "0", 10),
    };
    try runner.runWithOptions(.{
        .name = "slow-stop",
        .context = &probe,
        .scene_fn = Probe.scene,
        .start_fn = Probe.start,
        .event_fn = Probe.event,
        .stop_fn = Probe.stop,
    }, .{ .app_name = "slow-stop", .bundle_id = "dev.native-sdk.slow-stop" }, init);
}
