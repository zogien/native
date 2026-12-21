const std = @import("std");
const sdk = @import("native_sdk");

pub const WebResource = struct {
    prefix: []const u8,
    context: ?*anyopaque = null,
    on_request: *const fn (?*anyopaque, Request) void,

    pub const Header = struct { name: []const u8, value: []const u8 };
    pub const Request = struct {
        responder: Responder,
        window_id: ?sdk.WindowId,
        view_id: ?sdk.platform.ViewId,
        method: []const u8,
        path: []const u8,
        query: []const u8,
        headers: []const Header,
    };
    pub const Response = union(enum) {
        file: struct { path: []const u8, content_type: []const u8, headers: []const Header = &.{} },
        status: struct { code: u16, headers: []const Header = &.{} },
    };

    pub fn validate(self: WebResource) !void {
        const p = self.prefix;
        if (p.len < 2 or p[0] != '/' or p[p.len - 1] != '/' or std.mem.indexOfAny(u8, p, "?#\x00\r\n") != null)
            return error.InvalidWebResourcePrefix;
    }

    pub fn absoluteUrl(self: WebResource, buffer: []u8) ![]const u8 {
        try self.validate();
        const origin = switch (@import("builtin").os.tag) {
            .windows => "https://native-sdk-app.localhost",
            .macos, .linux => "zero://app",
            else => return error.UnsupportedWebResource,
        };
        return std.fmt.bufPrint(buffer, "{s}{s}", .{ origin, self.prefix });
    }

    /// Copyable across threads. A late or duplicate reply is a no-op.
    pub const Responder = struct {
        id: u64,

        pub fn respond(self: Responder, response: Response) !void {
            var arena = std.heap.ArenaAllocator.init(allocator);
            errdefer arena.deinit();
            const reply = try copyResponse(arena.allocator(), response);

            lock();
            defer mutex.unlock();
            var it = pending;
            while (it) |p| : (it = p.next) {
                if (p.id != self.id) continue;
                if (p.answer != null) break;
                // Posting under the lock fences host teardown. No native
                // task or application code runs until the UI turn.
                if (p.post(p.binding.host, p.id, deliver) == 0) return error.WakeNotPosted;
                p.answer = .{ .arena = arena, .reply = reply };
                return;
            }
            arena.deinit();
        }
    };
};

// C ABI in src/platform/web_resource.h
const Z = [*:0]const u8;
const RawHeader = extern struct { name: Z, value: Z };
const RawRequest = extern struct {
    window_id: u64,
    label: ?Z,
    method: Z,
    path_query: Z,
    headers: ?[*]const RawHeader,
    count: usize,
};
const Reply = extern struct {
    path: ?Z = null,
    content_type: ?Z = null,
    headers: ?[*]const RawHeader = null,
    count: usize = 0,
    status: c_int = 0,
};
const Deliver = *const fn (u64) callconv(.c) void;
const Post = *const fn (*anyopaque, u64, Deliver) callconv(.c) c_int;
const Finish = *const fn (?*anyopaque, *anyopaque, ?*const Reply) callconv(.c) void;
const Router = extern struct {
    prefix: [*]const u8,
    length: usize,
    begin: *const fn (*const Router, ?*anyopaque, *anyopaque, *const RawRequest, Post, Finish) callconv(.c) void = beginRequest,
    cancel: *const fn (*const Router, ?*anyopaque, ?*anyopaque) callconv(.c) void = cancel,
    deliver: Deliver = deliver,
};
extern fn native_sdk_set_web_resource(host: *anyopaque, router: ?*const Router) void;

pub const Binding = struct {
    router: Router,
    host: *anyopaque,
    runtime: *const sdk.Runtime,
    handler: WebResource,

    pub fn install(self: *Binding, host: *anyopaque, runtime: *const sdk.Runtime, handler: WebResource) void {
        self.* = .{
            .router = .{ .prefix = handler.prefix.ptr, .length = handler.prefix.len },
            .host = host,
            .runtime = runtime,
            .handler = handler,
        };
        native_sdk_set_web_resource(host, &self.router);
    }

    pub fn uninstall(self: *Binding) void {
        native_sdk_set_web_resource(self.host, null);
    }

    fn viewId(self: *const Binding, window_id: u64, label: []const u8) ?u64 {
        const runtime = self.runtime;
        if (std.mem.eql(u8, label, "main")) {
            for (runtime.windows[0..runtime.window_count]) |*window| {
                if (window.info.id == window_id) return window.main_view_id;
            }
        }
        for (runtime.webviews[0..runtime.webview_count]) |*view| {
            if (view.window_id == window_id and std.mem.eql(u8, label, view.label)) return view.id;
        }
        return null;
    }
};

// A responder and a posted wake carry only a never-reused number. The
// registration, native objects and reply bytes can all go away on cancel,
// even if a worker never responds or responds after a new app starts.
const allocator = std.heap.smp_allocator;
const Pending = struct {
    next: ?*Pending,
    id: u64,
    binding: *const Binding,
    view: ?*anyopaque,
    task: *anyopaque,
    post: Post,
    finish: Finish,
    answer: ?struct { arena: std.heap.ArenaAllocator, reply: Reply } = null,

    fn complete(self: *Pending, cancelled: bool) void {
        defer allocator.destroy(self);
        defer if (self.answer) |*a| a.arena.deinit();
        self.finish(self.view, self.task, if (cancelled) null else &self.answer.?.reply);
    }
};

var pending: ?*Pending = null;
var next_id: u64 = 1;
var mutex: std.atomic.Mutex = .unlocked;

fn lock() void {
    while (!mutex.tryLock()) std.atomic.spinLoopHint();
}

fn beginRequest(router: *const Router, view: ?*anyopaque, task: *anyopaque, raw: *const RawRequest, post: Post, finish: Finish) callconv(.c) void {
    const binding: *const Binding = @fieldParentPtr("router", router);
    const headers = allocator.alloc(WebResource.Header, raw.count) catch return finish(view, task, &.{ .status = 500 });
    defer allocator.free(headers);
    for (headers, 0..) |*h, i| {
        const pair = raw.headers.?[i];
        h.* = .{ .name = std.mem.span(pair.name), .value = std.mem.span(pair.value) };
    }
    const p = allocator.create(Pending) catch return finish(view, task, &.{ .status = 500 });
    lock();
    const id = next_id;
    next_id += 1;
    p.* = .{ .id = id, .binding = binding, .view = view, .task = task, .post = post, .finish = finish, .next = pending };
    pending = p;
    mutex.unlock();

    const url = std.mem.sliceTo(raw.path_query, '#');
    const end = std.mem.indexOfScalar(u8, url, '?') orelse url.len;
    binding.handler.on_request(binding.handler.context, .{
        .responder = .{ .id = id },
        .window_id = if (raw.window_id != 0) raw.window_id else null,
        .view_id = if (raw.label) |label| binding.viewId(raw.window_id, std.mem.span(label)) else null,
        .method = std.mem.span(raw.method),
        .path = url[0..end],
        .query = if (end < url.len) url[end + 1 ..] else "",
        .headers = headers,
    });
}

fn deliver(id: u64) callconv(.c) void {
    lock();
    var link = &pending;
    while (link.*) |p| : (link = &p.next) {
        if (p.id != id or p.answer == null) continue;
        link.* = p.next;
        mutex.unlock();
        return p.complete(false);
    }
    mutex.unlock();
}

fn cancel(router: *const Router, view: ?*anyopaque, task: ?*anyopaque) callconv(.c) void {
    var retired: ?*Pending = null;
    lock();
    var link = &pending;
    while (link.*) |p| {
        if (&p.binding.router == router and (view == null or p.view == view) and (task == null or p.task == task)) {
            link.* = p.next;
            p.next = retired;
            retired = p;
        } else link = &p.next;
    }
    mutex.unlock();
    while (retired) |p| {
        retired = p.next;
        p.complete(true);
    }
}

fn validHeaderValue(value: []const u8) bool {
    return std.unicode.utf8ValidateSlice(value) and std.mem.indexOfAny(u8, value, "\r\n\x00") == null;
}

fn copyResponse(a: std.mem.Allocator, response: WebResource.Response) !Reply {
    var reply: Reply = .{};
    const headers = switch (response) {
        .file => |f| blk: {
            if (!std.fs.path.isAbsolute(f.path) or !std.unicode.utf8ValidateSlice(f.path) or std.mem.indexOfScalar(u8, f.path, 0) != null) return error.InvalidResourcePath;
            if (std.mem.trim(u8, f.content_type, " \t").len == 0 or !validHeaderValue(f.content_type))
                return error.InvalidContentType;
            reply.path = try a.dupeZ(u8, f.path);
            reply.content_type = try a.dupeZ(u8, f.content_type);
            break :blk f.headers;
        },
        .status => |s| blk: {
            if (s.code < 400 or s.code > 599) return error.InvalidResourceStatus;
            reply.status = s.code;
            break :blk s.headers;
        },
    };
    const pairs = try a.alloc(RawHeader, headers.len);
    for (headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "Content-Length") or std.ascii.eqlIgnoreCase(h.name, "Content-Range") or
            std.ascii.eqlIgnoreCase(h.name, "Accept-Ranges") or (reply.path != null and std.ascii.eqlIgnoreCase(h.name, "Content-Type"))) continue;
        if (h.name.len == 0 or !validHeaderValue(h.value)) return error.InvalidResourceHeader;
        for (h.name) |c| {
            if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return error.InvalidResourceHeader;
        }
        pairs[reply.count] = .{ .name = try a.dupeZ(u8, h.name), .value = try a.dupeZ(u8, h.value) };
        reply.count += 1;
    }
    reply.headers = pairs.ptr;
    return reply;
}

test "web resources validate prefix and reply before accepting a file or status" {
    const noop = struct {
        fn receive(_: ?*anyopaque, _: WebResource.Request) void {}
    };
    var handler: WebResource = .{ .prefix = "/files/", .on_request = noop.receive };
    var url: [128]u8 = undefined;
    const origin = if (@import("builtin").os.tag == .windows) "https://native-sdk-app.localhost" else "zero://app";
    try std.testing.expectEqualStrings(origin ++ "/files/", try handler.absoluteUrl(&url));
    for ([_][]const u8{ "", "/", "files/", "/files", "/?query/", "/#fragment/" }) |bad| {
        handler.prefix = bad;
        try std.testing.expectError(error.InvalidWebResourcePrefix, handler.validate());
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.InvalidResourcePath, copyResponse(a, .{ .file = .{ .path = "relative", .content_type = "text/plain" } }));
    const path = if (@import("builtin").os.tag == .windows) "C:\\a" else "/a";
    try std.testing.expectError(error.InvalidContentType, copyResponse(a, .{ .file = .{ .path = path, .content_type = "" } }));
    for ([_]u16{ 200, 399, 600 }) |code|
        try std.testing.expectError(error.InvalidResourceStatus, copyResponse(a, .{ .status = .{ .code = code } }));
    try std.testing.expectError(error.InvalidResourceHeader, copyResponse(a, .{ .status = .{
        .code = 403,
        .headers = &.{.{ .name = "X-Test", .value = "a\r\nX-Other: b" }},
    } }));
    const reply = try copyResponse(a, .{ .file = .{
        .path = path,
        .content_type = "text/plain",
        .headers = &.{
            .{ .name = "Content-length", .value = "1" },
            .{ .name = "accept-ranges", .value = "none" },
            .{ .name = "Content-range", .value = "wrong" },
            .{ .name = "CONTENT-TYPE", .value = "wrong" },
            .{ .name = "Cache-Control", .value = "private" },
        },
    } });
    try std.testing.expectEqual(1, reply.count);
    try std.testing.expectEqualStrings("private", std.mem.span(reply.headers.?[0].value));
}

test "view and request retirement discard queued, duplicate and late replies" {
    const Probe = struct {
        responder: WebResource.Responder = undefined,
        posts: usize = 0,
        cancellations: usize = 0,
        deliveries: usize = 0,

        fn receive(ctx: ?*anyopaque, request: WebResource.Request) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            std.debug.assert(request.view_id == null and request.window_id == null);
            std.debug.assert(std.mem.eql(u8, request.path, "/files/a%20b"));
            std.debug.assert(std.mem.eql(u8, request.query, "q=1"));
            self.responder = request.responder;
        }

        fn post(ctx: *anyopaque, _: u64, _: Deliver) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.posts += 1;
            return 1;
        }

        fn finish(_: ?*anyopaque, ctx: *anyopaque, reply: ?*const Reply) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (reply) |value| {
                std.debug.assert(value.status == 403);
                self.deliveries += 1;
            } else self.cancellations += 1;
        }
    };
    var probe: Probe = .{};
    const binding: Binding = .{
        .router = .{ .prefix = "/files/", .length = 7 },
        .handler = .{ .prefix = "/files/", .on_request = Probe.receive, .context = &probe },
        .host = &probe,
        .runtime = undefined,
    };
    const router = &binding.router;
    defer router.cancel(router, null, null);
    const request: RawRequest = .{
        .window_id = 0,
        .label = null,
        .path_query = "/files/a%20b?q=1#skip",
        .method = "POST",
        .headers = null,
        .count = 0,
    };
    var view: u8 = 0;
    router.begin(router, &view, &probe, &request, Probe.post, Probe.finish);
    const first = probe.responder;
    try first.respond(.{ .status = .{ .code = 403 } });
    try first.respond(.{ .status = .{ .code = 500 } });
    router.cancel(router, &view, null);
    router.begin(router, &view, &probe, &request, Probe.post, Probe.finish);
    const second = probe.responder;
    router.cancel(router, null, &probe);
    router.begin(router, &view, &probe, &request, Probe.post, Probe.finish);
    router.deliver(first.id);
    try second.respond(.{ .status = .{ .code = 500 } });
    try probe.responder.respond(.{ .status = .{ .code = 403 } });
    router.deliver(probe.responder.id);
    router.deliver(probe.responder.id);
    try std.testing.expectEqual(2, probe.posts);
    try std.testing.expectEqual(2, probe.cancellations);
    try std.testing.expectEqual(1, probe.deliveries);
}
