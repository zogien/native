// Both desktop hosts support a plain window. The TypeScript canvas scaffold
// would require a GPU surface, which the Chromium host does not implement.
const std = @import("std");
const sdk = @import("native_sdk");
const runner = @import("runner");

const Msg = union(enum) { launch: sdk.EffectChannelEvent };
const Effects = sdk.Effects(Msg);

const Probe = struct {
    fx: Effects,
    io: std.Io,
    dir: std.Io.Dir,
    heartbeat: ?std.Io.File,
    confirm: bool,
    records: usize = 0,

    fn start(context: *anyopaque, runtime: *sdk.Runtime) !void {
        const self: *Probe = @ptrCast(@alignCast(context));
        self.fx.bindServices(&runtime.options.platform.services);
        // Let the cold Apple Event arrive before the core opens the source.
        try runtime.options.platform.services.startTimer(1, 100 * std.time.ns_per_ms, self.heartbeat != null);
    }

    fn event(context: *anyopaque, runtime: *sdk.Runtime, value: sdk.Event) !void {
        const self: *Probe = @ptrCast(@alignCast(context));
        switch (value) {
            .timer => |timer| {
                if (timer.id != 1) return;
                if (self.heartbeat) |file| return file.writeStreamingAll(self.io, ".");
                const handle = self.fx.openChannel(.{ .key = 1, .on_event = Effects.channelMsg(.launch) });
                const source = self.fx.startChannelSource(1, handle, "native-sdk.app.launches", if (self.confirm) "confirm" else "");
                if (source.state != .started) {
                    std.debug.print("opening launch source: {t} {s}\n", .{ source.state, source.bytes });
                    return error.SourceDidNotStart;
                }
            },
            .effects_wake => while (self.fx.takeMsg()) |msg| {
                if (msg.launch.kind != .data) return error.UnexpectedChannelEvent;
                var name: [32]u8 = undefined;
                const path = try std.fmt.bufPrint(&name, "{d}.bin", .{self.records});
                try self.dir.writeFile(self.io, .{ .sub_path = "next.tmp", .data = msg.launch.bytes });
                try self.dir.rename("next.tmp", self.dir, path, self.io);
                self.records += 1;
                if (std.mem.endsWith(u8, msg.launch.bytes, "://quit")) {
                    try runtime.options.platform.services.quitApp();
                }
            },
            else => {},
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const dir = try std.Io.Dir.cwd().openDir(init.io, init.environ_map.get("OPEN_PROBE_DIR") orelse return error.MissingProbeDirectory, .{});
    defer dir.close(init.io);
    const probe = try init.gpa.create(Probe);
    defer init.gpa.destroy(probe);
    probe.* = .{
        .fx = Effects.init(init.gpa),
        .io = init.io,
        .confirm = init.environ_map.get("OPEN_PROBE_CONFIRM") != null,
        .dir = dir,
        .heartbeat = if (init.environ_map.get("OPEN_PROBE_SILENT") != null) try dir.createFile(init.io, "ticks", .{}) else null,
    };
    defer if (probe.heartbeat) |file| file.close(init.io);
    defer probe.fx.deinit();
    try runner.runWithOptions(.{
        .name = "open-probe",
        .context = probe,
        .start_fn = Probe.start,
        .event_fn = Probe.event,
    }, .{ .app_name = "open-probe", .bundle_id = @embedFile("bundle-id") }, init);
}
