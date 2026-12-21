const std = @import("std");
const sdk = @import("native_sdk");
const runner = @import("runner");
const Resource = runner.WebResource;
const eql = std.mem.eql;

const Probe = struct {
    io: std.Io,
    thread: std.Thread.Id,
    child_url: []const u8 = undefined,
    child_id: ?u64 = null,
    main_id: ?u64 = null,
    image: []const u8,
    stream: []const u8,
    cancel: []const u8,
    streaming: bool = false,
    video: ?[]const u8,
    missing: []const u8,
    workers: [2]?std.Thread = .{ null, null },
    main_done: bool = false,
    child_done: bool = false,
    media_ranges: usize = 0,

    fn start(context: *anyopaque, runtime: *sdk.Runtime) !void {
        _ = context;
        try runtime.options.platform.services.startTimer(1, 50 * std.time.ns_per_ms, true);
    }

    fn event(context: *anyopaque, runtime: *sdk.Runtime, value: sdk.Event) !void {
        const self: *Probe = @ptrCast(@alignCast(context));
        if (value != .timer) return;
        if (self.child_id == null) {
            const child = try runtime.createView(.{
                .label = "dev",
                .kind = .webview,
                .url = self.child_url,
                .frame = sdk.geometry.RectF.init(0, 0, 160, 100),
            });
            self.child_id = child.id;
        }
        if (self.main_done and self.child_done) try runtime.quitApp();
    }

    fn delayed(io: std.Io, responder: Resource.Responder, path: []const u8) void {
        std.Io.sleep(io, .fromMilliseconds(300), .awake) catch unreachable;
        responder.respond(.{ .file = .{ .path = path, .content_type = "image/bmp", .headers = &headers } }) catch unreachable;
    }

    const headers = [_]Resource.Header{
        .{ .name = "Cache-Control", .value = "no-store" },
        .{ .name = "Access-Control-Allow-Origin", .value = "*" },
        .{ .name = "content-LENGTH", .value = "7" },
        .{ .name = "Content-Range", .value = "wrong" },
        .{ .name = "Accept-Ranges", .value = "none" },
    };

    fn onRequest(context: ?*anyopaque, req: Resource.Request) void {
        const self: *Probe = @ptrCast(@alignCast(context.?));
        if (self.thread != std.Thread.getCurrentId()) @panic("wrong thread");
        if (req.window_id) |id| if (id != 1) @panic("wrong window");
        if (!eql(u8, req.path, "/host/movie")) std.debug.print("view {?d} {s} {s}?{s}\n", .{ req.view_id, req.method, req.path, req.query });
        self.answer(req) catch |err| @panic(@errorName(err));
    }

    fn answer(self: *Probe, req: Resource.Request) !void {
        const path = req.path;
        if (!std.mem.startsWith(u8, path, "/host/")) return error.WrongPrefix;
        const r = req.responder;
        if (eql(u8, path, "/host/fail")) return error.PageFailed;
        if (eql(u8, path, "/host/done")) {
            if (eql(u8, req.query, "dev")) {
                if (req.view_id != null and req.view_id != self.child_id) return error.WrongChild;
                self.child_done = true;
            } else {
                self.main_id = req.view_id;
                self.main_done = true;
            }
        } else if (eql(u8, path, "/host/delay") or eql(u8, path, "/host/cancel")) {
            const slot: usize = if (eql(u8, path, "/host/delay")) 0 else 1;
            if (self.workers[slot] != null) return error.Duplicate;
            self.workers[slot] = try std.Thread.spawn(.{}, delayed, .{ self.io, r, if (slot == 0) self.image else self.cancel });
            return;
        } else if (eql(u8, path, "/host/stream")) {
            self.streaming = true;
            return r.respond(.{ .file = .{ .path = self.stream, .content_type = "application/octet-stream", .headers = &headers } });
        } else if (eql(u8, path, "/host/movie")) {
            for (req.headers) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "Range")) {
                    if (self.media_ranges < 2) std.debug.print("media {s}\n", .{h.value});
                    self.media_ranges += 1;
                }
            }
            return r.respond(.{ .file = .{ .path = self.video.?, .content_type = "video/mp4" } });
        } else if (eql(u8, path, "/host/picture") or eql(u8, path, "/host/missing")) {
            if (eql(u8, req.method, "POST")) {
                if (!eql(u8, req.query, "x=a%20b")) return error.WrongQuery;
                for (req.headers) |h| {
                    if (std.ascii.eqlIgnoreCase(h.name, "X-Probe") and eql(u8, h.value, "yes")) break;
                } else return error.MissingHeader;
            }
            try r.respond(.{ .file = .{
                .path = if (eql(u8, path, "/host/missing")) self.missing else self.image,
                .content_type = "image/bmp",
                .headers = &headers,
            } });
            return r.respond(.{ .status = .{ .code = 500 } });
        }
        try r.respond(.{ .status = .{ .code = 451, .headers = &headers } });
    }
};

pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    const origin = env.get("PROBE_ORIGIN").?;
    var probe: Probe = .{
        .io = init.io,
        .thread = std.Thread.getCurrentId(),
        .image = env.get("PROBE_IMAGE").?,
        .stream = env.get("PROBE_STREAM").?,
        .cancel = env.get("PROBE_CANCEL").?,
        .video = env.get("PROBE_VIDEO"),
        .missing = env.get("PROBE_MISSING").?,
    };
    defer for (probe.workers) |worker| {
        if (worker) |thread| thread.join();
    };
    const resources: Resource = .{ .prefix = "/host/", .context = &probe, .on_request = Probe.onRequest };
    var url: [256]u8 = undefined;
    var base: [128]u8 = undefined;
    probe.child_url = try std.fmt.bufPrint(&url, "{s}/#{s}", .{ origin, try resources.absoluteUrl(&base) });
    try runner.runWithOptions(.{
        .name = "web-resource-probe",
        .context = &probe,
        .start_fn = Probe.start,
        .event_fn = Probe.event,
        .source = sdk.WebViewSource.assets(.{ .root_path = env.get("PROBE_ROOT").?, .spa_fallback = true }),
    }, .{
        .app_name = "web-resource-probe",
        .bundle_id = "dev.native_sdk.web-resource-probe",
        .web_resource = resources,
        .security = .{ .navigation = .{ .allowed_origins = &.{ "zero://app", origin } } },
    }, init);
    if (!probe.main_done or !probe.child_done or !probe.streaming or probe.workers[0] == null or probe.workers[1] == null) return error.Incomplete;
    if (probe.main_id == probe.child_id) return error.DuplicateViewId;
    if (@import("builtin").os.tag != .linux and probe.main_id == null) return error.MissingViewId;
    if (probe.video != null and probe.media_ranges < 2) return error.NoSeek;
    std.debug.print("PASS: host resources, {d} media ranges\n", .{probe.media_ranges});
}
