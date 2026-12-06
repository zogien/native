const std = @import("std");
const json = @import("json");
const bridge = @import("../bridge/root.zig");
const engine = @import("../updater/engine.zig");
const coordination = @import("builtin_coordination_policy.zig");
const jsonStringField = @import("bridge_payload.zig").jsonStringField;

pub const prefix = engine.request_prefix;
pub const Reply = struct { bytes: []const u8, quit: bool = false };

pub fn verbForCommand(command: []const u8) coordination.Verb {
    inline for (.{ "status", "check", "download", "cancel", "discard", "notes", "restart", "channel" }) |name| {
        if (std.mem.eql(u8, command, prefix ++ name)) return @field(coordination.Verb, "updates_" ++ name);
    }
    return .unknown;
}

pub fn dispatch(verb: coordination.Verb, request: bridge.Request, result: []u8, response: []u8) Reply {
    var storage = json.StringStorage.init(result);
    const payload: []const u8 = switch (verb) {
        .updates_channel => jsonStringField(request.payload, "channel", &storage) orelse
            return .{ .bytes = bridge.writeErrorResponse(response, request.id, .invalid_request, "Expected a channel name") },
        .updates_status, .updates_notes, .updates_check, .updates_download, .updates_cancel, .updates_discard, .updates_restart => "",
        else => return .{ .bytes = bridge.writeErrorResponse(response, request.id, .unknown_command, "Unknown updates command") },
    };
    var output: [engine.max_response_bytes]u8 = undefined;
    const reply = engine.handleRequest(request.command, payload, &output);
    if (!reply.ok) return .{ .bytes = bridge.writeErrorResponse(response, request.id, .handler_failed, reply.bytes) };
    const value = if (verb == .updates_status or verb == .updates_notes) value: {
        var writer = std.Io.Writer.fixed(result);
        json.writeString(&writer, reply.bytes) catch return .{ .bytes = bridge.writeErrorResponse(response, request.id, .internal_error, "Native response buffer is too small") };
        break :value writer.buffered();
    } else "null";
    return .{ .bytes = bridge.writeSuccessResponse(response, request.id, value), .quit = reply.quit };
}

pub fn Subscription(comptime Runtime: type) type {
    const Methods = @import("builtin_bridge.zig").RuntimeBuiltinBridge(Runtime);
    return struct {
        const Self = @This();
        attached: bool = false,
        mutex: std.atomic.Mutex = .unlocked,
        pending: [engine.max_status_bytes]u8 = undefined,
        len: usize = 0,

        pub fn start(self: *Self, runtime: *Runtime) !void {
            if (self.attached) return;
            for (runtime.options.builtin_bridge.commands) |command| {
                if (verbForCommand(command.name) == .unknown) continue;
                const origin = if (command.origins.len > 0) command.origins[0] else "";
                if (!Methods.allowsBuiltinBridgeCommand(runtime, command.name, origin, null)) continue;
                try engine.attach(.{ .context = runtime, .post = post });
                self.attached = true;
                break;
            }
        }

        pub fn stop(self: *Self, runtime: *Runtime) void {
            if (!self.attached) return;
            engine.detach(.{ .context = runtime, .post = post });
            self.attached = false;
            self.len = 0;
        }

        fn lock(self: *Self) void {
            while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        }

        fn post(context: *anyopaque, bytes: []const u8) engine.Posted {
            const runtime: *Runtime = @ptrCast(@alignCast(context));
            const self = &runtime.update_status;
            self.lock();
            @memcpy(self.pending[0..bytes.len], bytes);
            self.len = bytes.len;
            self.mutex.unlock();
            runtime.options.platform.services.wake() catch {};
            return .delivered;
        }

        pub fn deliver(self: *Self, runtime: *Runtime) !void {
            if (!self.attached) return;
            var snapshot: [engine.max_status_bytes]u8 = undefined;
            self.lock();
            const bytes = snapshot[0..self.len];
            @memcpy(bytes, self.pending[0..self.len]);
            self.len = 0;
            self.mutex.unlock();
            if (bytes.len == 0) return;
            var detail: [engine.max_status_bytes * 6 + 2]u8 = undefined;
            var writer = std.Io.Writer.fixed(&detail);
            try json.writeString(&writer, bytes);
            var failure: ?anyerror = null;
            for (runtime.windows[0..runtime.window_count]) |window| {
                if (!window.info.open) continue;
                runtime.emitWindowEvent(window.info.id, "updates:status", writer.buffered()) catch |err| {
                    failure = err;
                };
            }
            if (failure) |err| return err;
        }
    };
}
