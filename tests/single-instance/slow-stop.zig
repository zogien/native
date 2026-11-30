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

    fn scene(_: *anyopaque) !sdk.ShellConfig {
        // The probe only needs a native window and the host event loop.
        return .{ .windows = &.{.{ .label = "main" }} };
    }

    fn start(context: *anyopaque, runtime: *sdk.Runtime) !void {
        const self: *Probe = @ptrCast(@alignCast(context));
        self.fx.bindServices(&runtime.options.platform.services);
        const handle = self.fx.openChannel(.{ .key = 1, .on_event = Effects.channelMsg(.launch) });
        const source = self.fx.startChannelSource(1, handle, "native-sdk.app.launches", "");
        if (source.state != .started) return error.LaunchSourceFailed;
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = self.log, .data = self.launch });
        if (self.delay != 0) try runtime.options.platform.services.startTimer(1, 100 * std.time.ns_per_ms, false);
    }

    fn event(_: *anyopaque, runtime: *sdk.Runtime, value: sdk.Event) !void {
        if (value == .timer and value.timer.id == 1) try runtime.quitApp();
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
    var record: [4096]u8 = undefined;
    var writer = sdk.single_instance.LaunchWriter.init(&record, cwd[0..n]);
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
