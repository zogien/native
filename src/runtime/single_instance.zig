//! Single-instance ownership (manifest `single_instance`): one process per
//! data directory owns the app's data. The first launch to claim ownership becomes the
//! primary. A later launch hands its working directory and arguments to
//! the primary, reports the delivery through its exit code, and exits
//! before any window exists. The primary's core receives each launch on
//! the `native-sdk.app.launches` channel source (`attach`) as one `"data"`
//! event and decides what to do with it. macOS also delivers LaunchServices
//! file and URL opens on this source, including cold starts and standalone
//! instances. An empty working directory identifies those records. A serial
//! host queue preserves their order while the core opens the source.
//!
//! Windows uses a message-mode named pipe created with
//! FILE_FLAG_FIRST_PIPE_INSTANCE is both the ownership lock and the
//! notification endpoint. The kernel retires it with the process, so a
//! normal exit or a crash leaves no stale ownership. macOS and Linux hold
//! a kernel lock in the data directory and serve same-user launches on
//! a Unix socket whose address the owner publishes in that lock file.
const std = @import("std");
const builtin = @import("builtin");
const effects = @import("effects.zig");
const clock = @import("clock.zig");
const app_data = @import("app_dirs").app_data;

const is_windows = builtin.os.tag == .windows;
const is_posix_desktop = builtin.os.tag == .macos or (builtin.os.tag == .linux and !builtin.abi.isAndroid());

pub const source_name = "native-sdk.app.launches";

/// One launch notification is the later process's working directory,
/// then each of its arguments (argv[0] and the SDK's `--native-data-dir`
/// excluded: `app_dirs.app_data.ArgumentFilter`), every field preceded by
/// a NUL except the first. Paths and arguments never contain NUL, so the
/// split is unambiguous; a launch without arguments is the bare working
/// directory. The bound is the channel's post bound.
pub const max_launch_bytes = effects.max_launch_record_bytes;
const legacy_limit = effects.max_effect_channel_bytes;

/// Hold for macOS system opens, which have no waiting launcher.
pub const hold_ms: u64 = 5_000;

/// A later launch's whole budget: waiting for a free endpoint, the
/// primary's hold, and the reply.
pub const notify_timeout_ms: u64 = 10_000;

/// What a later launch learned. Each member has its own exit code so a
/// launching shell or script can tell the outcomes apart.
pub const NotifyResult = enum {
    /// The primary queued the launch, or its core explicitly accepted it.
    delivered,
    /// No reply arrived within `notify_timeout_ms`.
    not_responding,
    /// No live listener on the first poll at or after the hold deadline.
    not_listening,
    /// The source's event queue was full.
    queue_full,
    /// The launch exceeds `max_launch_bytes`; nothing was sent.
    too_large,
    /// The primary's endpoint could not be reached, or it is not owned
    /// by this user in this login session.
    ipc_failed,
    rejected,
    closing,

    pub fn exitCode(self: NotifyResult) u8 {
        return switch (self) {
            .delivered => 0,
            .not_responding => 3,
            .not_listening => 4,
            .queue_full => 5,
            .too_large => 6,
            .ipc_failed => 7,
            .rejected => 8,
            .closing => 9,
        };
    }

    pub fn describe(self: NotifyResult) []const u8 {
        return switch (self) {
            .delivered => "launch delivered to the running instance",
            .not_responding => "the running instance did not respond",
            .not_listening => "the running instance is not listening for launches (its core never opened " ++ source_name ++ ")",
            .queue_full => "the running instance's launch queue is full",
            .too_large => "the launch record exceeds the peer's size limit (256 KiB, or 4096 bytes with older versions)",
            .rejected => "the application rejected the launch",
            .closing => "the running instance is shutting down",
            .ipc_failed => "the running instance's endpoint could not be reached or verified",
        };
    }
};

pub const Claim = union(enum) {
    /// This process owns the app and serves later launches.
    primary,
    /// Another process owns the app; this launch was handed over (or
    /// not), and the process should exit with `result.exitCode()`.
    secondary: NotifyResult,
    /// Ownership is unavailable; the process runs as an ordinary
    /// instance. The reason is static text.
    standalone: []const u8,
};

/// The data directory to claim. Windows also uses the scope to name its
/// per-user, per-session pipe. POSIX identifies the opened lock file.
pub const Scope = union(enum) {
    /// The default data directory, keyed by the app's bundle id. The
    /// Windows endpoint keeps the name it had before a data directory
    /// could be overridden, so a running older version of the app and a
    /// newly started newer one still find each other.
    app: []const u8,
    /// A data directory moved under an override root, keyed by that
    /// root's canonical absolute path (`AppData.root`, which is one
    /// spelling per folder). One root has one owner; different roots of
    /// one app run side by side.
    root: []const u8,

    /// The scope a launch claims for its resolved directories, chosen by
    /// the data directory in use rather than by how it was named: an
    /// override whose `data` folder is the default data directory (a
    /// root at the default location) claims the app, like a launch with
    /// no override, so the two never own one set of files at once.
    pub fn of(bundle_id: []const u8, data: *const app_data.AppData) Scope {
        return if (data.usesDefaultData()) .{ .app = bundle_id } else .{ .root = data.root };
    }

    pub const digest_len = 16;

    /// A fixed-size digest of the scope for one OS user, for endpoint
    /// names that cannot hold a whole path. `user` is any stable bytes
    /// naming the user (the SID text on Windows or the POSIX uid). The scope's form is
    /// hashed with its value, so an `.app` scope and a `.root` scope never
    /// digest alike, even for equal strings. The Windows `.app` endpoint
    /// does not use this: it keeps its original name formula.
    pub fn digest(self: Scope, user: []const u8) [digest_len]u8 {
        return endpointDigest(@tagName(self), switch (self) {
            .app, .root => |value| value,
        }, user);
    }
};

fn endpointDigest(kind: []const u8, key: []const u8, user: []const u8) [Scope.digest_len]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("native-sdk.instance\x00");
    hasher.update(kind);
    hasher.update("\x00");
    hasher.update(key);
    hasher.update("\x00");
    hasher.update(user);
    var full: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&full);
    return full[0..Scope.digest_len].*;
}

/// Claims ownership of `scope`. Only the first call in a process claims;
/// every later call answers null, so a process that fell back to
/// `.standalone` never re-attempts after its startup work has begun.
pub fn claim(io: std.Io, gpa: std.mem.Allocator, args: std.process.Args, scope: Scope) ?Claim {
    return claimWithVersion(io, gpa, args, scope, "");
}

/// Manifest-aware claim used by the generated and Zig app runners.
pub fn claimWithVersion(io: std.Io, gpa: std.mem.Allocator, args: std.process.Args, scope: Scope, version: []const u8) ?Claim {
    if (!beginClaim()) return null;
    if (comptime is_windows) return claimWindows(io, gpa, args, scope, version);
    if (comptime is_posix_desktop) return Posix.claimScope(io, gpa, args, scope, version) catch
        .{ .standalone = "the instance lock could not be opened, verified, or acquired" };
    return .{ .standalone = "single_instance is not implemented on this platform yet" };
}

/// True exactly once per process: for the first claim attempt.
fn beginClaim() bool {
    owner.lock();
    defer owner.unlock();
    if (owner.claim_started) return false;
    owner.claim_started = true;
    return true;
}

/// Whether this process owns the app.
pub fn owned() bool {
    owner.lock();
    defer owner.unlock();
    return owner.owned;
}

/// The `native-sdk.app.launches` channel source: the core's open hands
/// the posting handle to the listener. A reopen replaces the previous
/// handle; launches held while no handle was live deliver to the new one.
pub fn attach(payload: []const u8, handle: effects.ChannelHandle) !void {
    const both = std.mem.eql(u8, payload, "confirm,info");
    const confirm = both or std.mem.eql(u8, payload, "confirm");
    const info = both or std.mem.eql(u8, payload, "info");
    if (payload.len != 0 and !confirm and !info) return error.InvalidChannelSourceArguments;
    if (comptime !is_windows and !is_posix_desktop) return error.UnsupportedChannelSource;
    owner.lock();
    defer owner.unlock();
    if (builtin.os.tag != .macos and !owner.owned) return error.SingleInstanceNotOwned;
    handle.attachLaunchSource();
    owner.handle = handle;
    owner.confirm = confirm;
    owner.info = info;
}

/// Encodes one launch into a caller-owned buffer (see `max_launch_bytes`).
pub const LaunchWriter = struct {
    buffer: []u8,
    len: usize = 0,
    overflow: bool = false,

    pub fn init(buffer: []u8, cwd: []const u8) LaunchWriter {
        var writer: LaunchWriter = .{ .buffer = buffer };
        writer.append(cwd);
        return writer;
    }

    pub fn addArgument(self: *LaunchWriter, argument: []const u8) void {
        self.append("\x00");
        self.append(argument);
    }

    /// The encoded launch, or null when it did not fit.
    pub fn bytes(self: *const LaunchWriter) ?[]const u8 {
        return if (self.overflow) null else self.buffer[0..self.len];
    }

    fn append(self: *LaunchWriter, chunk: []const u8) void {
        if (self.overflow) return;
        if (chunk.len > self.buffer.len - self.len) {
            self.overflow = true;
            return;
        }
        @memcpy(self.buffer[self.len..][0..chunk.len], chunk);
        self.len += chunk.len;
    }
};

/// A frontend shell owns the launch source instead of opening a core
/// channel. Attach before claiming the instance so even a slow WebView
/// startup can acknowledge a handoff as soon as the bytes are owned.
/// The listener and macOS open queue are producers. Only the main page
/// consumes records, on the runtime thread.
pub const PageLaunches = struct {
    pub const Record = struct { id: u64, bytes: []const u8 };
    // Small records each own an allocation. Bound both their number and
    // the payload retained for a page that never subscribes or acknowledges.
    const max_records = 64;
    const max_pending_bytes = 4 * 1024 * 1024;
    allocator: std.mem.Allocator,
    records: std.Deque(Record) = .empty,
    pending_bytes: usize = 0,
    ready_pending: bool = false,
    next_id: u64 = 1,
    wake_context: ?*anyopaque = null,
    wake_fn: ?*const fn (*anyopaque) void = null,

    pub fn attachPage(self: *PageLaunches) void {
        owner.lock();
        defer owner.unlock();
        std.debug.assert(owner.page == null and owner.handle == null);
        owner.page = self;
    }

    /// The first-party host wake is enqueue-only. Register and revoke it
    /// under the producer lock so no wake can outlive the platform.
    pub fn setWake(self: *PageLaunches, context: ?*anyopaque, wake_fn: ?*const fn (*anyopaque) void) void {
        owner.lock();
        defer owner.unlock();
        self.wake_context = context;
        self.wake_fn = wake_fn;
    }

    pub fn deinit(self: *PageLaunches) void {
        owner.lock();
        if (owner.page == self) owner.page = null;
        owner.unlock();
        while (self.records.popFront()) |record| self.allocator.free(record.bytes);
        self.records.deinit(self.allocator);
    }

    // Called under owner.lock(). The launcher never waits on JavaScript.
    fn post(self: *PageLaunches, bytes: []const u8) Reply {
        if (self.records.len >= max_records or bytes.len > max_pending_bytes - self.pending_bytes) return .queue_full;
        const copy = self.allocator.dupe(u8, bytes) catch return .queue_full;
        self.records.pushBack(self.allocator, .{ .id = self.next_id, .bytes = copy }) catch {
            self.allocator.free(copy);
            return .queue_full;
        };
        self.pending_bytes += bytes.len;
        self.next_id += 1;
        self.ready_pending = true;
        if (self.wake_fn) |wake| wake(self.wake_context.?);
        return .accepted;
    }

    /// Effects wakes are shared with other producers. Coalesce arrivals
    /// until the next wake without re-announcing an unacknowledged head.
    pub fn takeReady(self: *PageLaunches) bool {
        owner.lock();
        defer owner.unlock();
        const ready = self.ready_pending;
        self.ready_pending = false;
        return ready;
    }

    /// The returned allocation stays valid until the consumer acknowledges
    /// that exact record. A reload or a duplicate ack cannot skip an item.
    pub fn next(self: *PageLaunches, acknowledged: ?u64) ?Record {
        owner.lock();
        defer owner.unlock();
        const head = self.records.front() orelse return null;
        if (acknowledged != head.id) return head;
        const removed = self.records.popFront().?;
        self.pending_bytes -= removed.bytes.len;
        self.allocator.free(removed.bytes);
        if (self.records.len == 0) self.ready_pending = false;
        return self.records.front();
    }
};

/// Serializes source changes, launch posts and replies. Polling sleeps
/// take place outside the lock.
const Owner = struct {
    mutex: std.atomic.Mutex = .unlocked,
    claim_started: bool = false,
    owned: bool = false,
    handle: ?effects.ChannelHandle = null,
    page: ?*PageLaunches = null,
    closing: bool = false,
    activation_token: ?ActivationToken = null,
    confirm: bool = false,
    info: bool = false,
    // The endpoint serves one client at a time. System opens never occupy this slot.
    pending: ?Pending = null,
    // Only the serial IPC listener registers here, before it posts to the core.
    // Registration lasts through the transport write, even after token consumption.
    active_reply: ?struct { io: std.Io, deadline: u64 } = null,
    reply_finished: std.Io.Event = .unset,

    fn lock(self: *Owner) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *Owner) void {
        self.mutex.unlock();
    }
};

var owner: Owner = .{};

/// A received desktop activation token. The host owns the bytes after
/// taking it and releases them with deinit, including when it is too old.
pub const ActivationToken = struct {
    bytes: []const u8,
    received_ms: u64,

    pub fn deinit(self: ActivationToken) void {
        std.heap.page_allocator.free(self.bytes);
    }
};

/// Transfers the latest IPC token to the host exactly once. received_ms
/// uses the runtime monotonic clock and includes time spent waiting for
/// the core to open or drain its launch channel.
pub fn takeActivationToken() ?ActivationToken {
    owner.lock();
    defer owner.unlock();
    const pending = owner.activation_token;
    owner.activation_token = null;
    return pending;
}

/// How long after receipt a forwarded token may still raise a window.
/// The compositor ends a launch's startup sequence on its own a while
/// after the launcher made the token (mutter: about 15 s, measured on
/// GNOME 46), and an ended token raises nothing. The launcher's own
/// budget bounds the useful window too.
pub const activation_token_max_age_ms: u64 = notify_timeout_ms;

/// Takes the pending token if it is at most `activation_token_max_age_ms`
/// old at `now_ms` (the runtime monotonic clock). An older token is
/// consumed and released, so a later present never revives it.
pub fn takeFreshActivationToken(now_ms: u64) ?ActivationToken {
    const token = takeActivationToken() orelse return null;
    if (now_ms -| token.received_ms > activation_token_max_age_ms) {
        token.deinit();
        return null;
    }
    return token;
}

/// The GTK host's source of the pending token, called on the GTK thread
/// right before a window is presented; the owner mutex makes the take
/// safe against the IPC listener storing a newer token. Copies a fresh
/// token into `out` with a terminating NUL and returns its length, or
/// returns 0 when there is none. Taking consumes the token either way:
/// one launch raises one window once.
pub fn takeHostActivationToken(out: [*]u8, capacity: usize) callconv(.c) usize {
    return copyFreshActivationToken(out[0..capacity], clock.monotonicMs());
}

fn copyFreshActivationToken(out: []u8, now_ms: u64) usize {
    const token = takeFreshActivationToken(now_ms) orelse return 0;
    defer token.deinit();
    // A token the buffer cannot hold whole, or one with an embedded NUL,
    // is no token a compositor issued; drop it rather than truncate.
    if (token.bytes.len == 0 or token.bytes.len >= out.len) return 0;
    if (std.mem.indexOfScalar(u8, token.bytes, 0) != null) return 0;
    @memcpy(out[0..token.bytes.len], token.bytes);
    out[token.bytes.len] = 0;
    return token.bytes.len;
}

/// The primary's answer to one launch, as it crosses the endpoint.
const Reply = enum(u8) {
    accepted = 0,
    not_listening = 1,
    queue_full = 2,
    too_large = 3,
    bad_request = 4,
    closing = 5,
    rejected = 6,
    nsl4_ready = 7,
    _,
};

const max_reason_bytes = 1024;
const Token = [16]u8;

const Response = struct {
    code: Reply,
    reason: [max_reason_bytes]u8 = undefined,
    reason_len: usize = 0,

    fn encode(self: *const Response, out: *[reply_capacity]u8) []const u8 {
        out[0] = @intFromEnum(self.code);
        @memcpy(out[1..][0..self.reason_len], self.reason[0..self.reason_len]);
        return out[0 .. 1 + self.reason_len];
    }
};

const Pending = struct {
    token: Token,
    deadline: u64,
    response: ?Response = null,
};

pub fn beginClosing() void {
    owner.lock();
    owner.closing = true;
    const active = owner.active_reply;
    owner.unlock();

    // The host may exit immediately after its stop hook. Give the listener
    // time to send the answer on this connection before the OS tears it down.
    // Closing prevents a later connection from extending the wait.
    if (active) |reply| {
        while (remainingMs(reply.deadline)) |ms| {
            owner.reply_finished.waitTimeout(reply.io, .{ .duration = .{
                .raw = .fromMilliseconds(@intCast(ms)),
                .clock = .awake,
            } }) catch continue;
            break;
        }
    }
}

pub const reply_name = "native-sdk.app.launchReply";

/// Null means the response was accepted for the waiting connection.
pub fn launchReply(token: []const u8, accepted: bool, reason: []const u8) ?[]const u8 {
    if (token.len != @sizeOf(Token) or reason.len > max_reason_bytes or !std.unicode.utf8ValidateSlice(reason)) return "invalid_request";
    for (token) |ch| switch (ch) {
        '0'...'9', 'a'...'f' => {},
        else => return "invalid_request",
    };
    owner.lock();
    defer owner.unlock();
    if (!owner.owned) return "unsupported";
    const pending = if (owner.pending) |*p| p else return "unknown_token";
    if (owner.closing or pending.response != null or remainingMs(pending.deadline) == null or
        !std.mem.eql(u8, &pending.token, token)) return "unknown_token";
    pending.response = .{ .code = if (accepted) .accepted else .rejected };
    if (!accepted) {
        @memcpy(pending.response.?.reason[0..reason.len], reason);
        pending.response.?.reason_len = reason.len;
    }
    return null;
}

pub const LauncherInfo = struct {
    version: []const u8,
    /// The later process's absolute executable path. A Linux launch from
    /// an AppImage reports the AppImage file instead: the executable it
    /// ran lives in a mount that disappears once that process exits.
    executable_path: []const u8,
};

// The base record starts with an absolute cwd or an empty field, so this
// byte can only lead a record carrying launcher information.
const info_tag = 0xfe;

const Launch = struct {
    limit: usize = max_launch_bytes,
    // Older frames without a launcher deadline retain their five-second hold.
    hold_deadline: ?u64 = null,
    activation_token: []const u8 = "",
    base: []const u8,
    info: ?LauncherInfo = null,

    fn decode(bytes: []const u8) !Launch {
        if (bytes.len == 0 or bytes[0] != info_tag) return .{ .base = bytes };
        var fields = std.mem.splitScalar(u8, bytes[1..], 0);
        const version = fields.next().?;
        const path = fields.next() orelse return error.InvalidLaunch;
        if (version.len == 0 or path.len == 0 or fields.index == null) return error.InvalidLaunch;
        return .{ .base = fields.rest(), .info = .{ .version = version, .executable_path = path } };
    }

    fn encodedSize(self: Launch, include_info: bool) usize {
        if (include_info) if (self.info) |info| return self.base.len + 3 + info.version.len + info.executable_path.len;
        return self.base.len;
    }

    // Reserve space for the entire base before considering optional fields.
    fn write(self: Launch, out: []u8, include_info: bool) []u8 {
        var at: usize = 0;
        if (include_info) if (self.info) |info| {
            var prefix = LaunchWriter.init(out[0 .. out.len - self.base.len], &.{info_tag});
            prefix.append(info.version);
            prefix.addArgument(info.executable_path);
            prefix.append("\x00");
            if (prefix.bytes()) |bytes| at = bytes.len;
        };
        @memcpy(out[at..][0..self.base.len], self.base);
        return out[0 .. at + self.base.len];
    }
};

/// Borrows the channel event bytes. The argument iterator preserves empty arguments.
pub const LaunchRecord = struct {
    token: []const u8,
    info: ?LauncherInfo,
    cwd: []const u8,
    arguments: std.mem.SplitIterator(u8, .scalar),
};

pub fn parseLaunch(bytes: []const u8, confirm: bool) !LaunchRecord {
    var fields = std.mem.splitScalar(u8, bytes, 0);
    const token = if (confirm) fields.next().? else "";
    if (confirm and fields.index == null) return error.InvalidLaunch;
    const launch = try Launch.decode(fields.rest());
    var base = std.mem.splitScalar(u8, launch.base, 0);
    const cwd = base.next().?;
    return .{ .token = token, .info = launch.info, .cwd = cwd, .arguments = base };
}

const Sink = struct {
    context: *anyopaque,
    deliver_fn: *const fn (*anyopaque, Launch, u64) ?Response,

    fn deliver(self: Sink, launch: Launch, deadline: u64) ?Response {
        return self.deliver_fn(self.context, launch, deadline);
    }
};

/// System opens still get one attempt on the final poll. IPC must finish
/// admission early enough for the peer (and optionally the app) to reply.
fn deliverToCore(io: std.Io, launch: Launch, hold_deadline: u64, reply_deadline: ?u64) ?Response {
    const received_ms = clock.monotonicMs();
    // A page has no channel handle but owes the launcher the same full
    // reply at the cutoff. Only a core channel counts timed-out posts.
    var full: ?struct { handle: ?effects.ChannelHandle } = null;
    while (true) {
        owner.lock();
        const cutoff = if (reply_deadline) |deadline|
            @min(hold_deadline, deadline -| (if (owner.handle != null and owner.confirm) confirmation_grace_ms else reply_grace_ms))
        else
            hold_deadline;
        const result: ?Reply = if (owner.closing) .closing else if (reply_deadline != null and remainingMs(cutoff) == null)
            .not_listening
        else
            postLaunch(io, launch, reply_deadline, if (reply_deadline != null) cutoff else null);
        if (result == .not_listening) {
            defer owner.unlock();
            if (full) |queue| {
                if (queue.handle) |handle| handle.countFullTimeout();
                return .{ .code = .queue_full };
            }
            return .{ .code = .not_listening };
        }
        full = if (result == .queue_full) .{ .handle = owner.handle } else null;
        if (result == .accepted and reply_deadline != null) {
            if (owner.activation_token) |previous| previous.deinit();
            owner.activation_token = null;
            if (launch.activation_token.len != 0) {
                if (std.heap.page_allocator.dupe(u8, launch.activation_token)) |bytes| {
                    owner.activation_token = .{ .bytes = bytes, .received_ms = received_ms };
                } else |_| {}
            }
        }
        const waiting = result == .accepted and reply_deadline != null and owner.pending != null;
        owner.unlock();
        if (waiting) return waitForReply(io);
        if (result) |code| {
            if (code != .queue_full or reply_deadline == null) return .{ .code = code };
        } else if (reply_deadline == null and remainingMs(cutoff) == null) return .{ .code = .not_listening };
        const ms = remainingMs(cutoff) orelse continue;
        std.Io.sleep(io, .fromMilliseconds(@intCast(@min(25, ms))), .awake) catch return .{ .code = result orelse .not_listening };
    }
}

// Called under the owner lock so closing, changing channels, and publishing
// a record with its token are ordered with respect to each other.
fn postLaunch(io: std.Io, launch: Launch, reply_deadline: ?u64, cutoff: ?u64) ?Reply {
    if (owner.closing) return .closing;
    const limit = if (reply_deadline == null and owner.page == null) legacy_limit else launch.limit;
    if (launch.base.len > limit) return .too_large;
    if (owner.page) |page| return page.post(launch.base);
    const handle = owner.handle orelse return null;
    var token: Token = undefined;
    const token_size: usize = if (!owner.confirm) 0 else if (reply_deadline != null) token.len + 1 else 1;
    if (token_size + launch.base.len > limit) return .too_large;
    const needed = @min(limit, token_size + launch.encodedSize(owner.info));
    var small: [legacy_limit]u8 = undefined;
    const record = if (needed <= small.len) small[0..needed] else std.heap.page_allocator.alloc(u8, needed) catch return .queue_full;
    defer if (needed > small.len) std.heap.page_allocator.free(record);
    if (owner.confirm) {
        if (reply_deadline != null) {
            var random: [8]u8 = undefined;
            io.randomSecure(&random) catch return .bad_request;
            token = std.fmt.bytesToHex(random, .lower);
            record[0..token.len].* = token;
        }
        record[token_size - 1] = 0;
    }
    const body = launch.write(record[token_size..], owner.info);
    const bytes = record[0 .. token_size + body.len];
    return switch (handle.postUntil(bytes, cutoff == null, cutoff) orelse return .not_listening) {
        .accepted => blk: {
            if (owner.confirm) if (reply_deadline) |deadline| {
                owner.pending = .{ .token = token, .deadline = deadline };
            };
            break :blk .accepted;
        },
        .dropped_full => .queue_full,
        .dropped_oversized => .too_large,
        .closed => blk: {
            owner.handle = null;
            break :blk null;
        },
    };
}

fn waitForReply(io: std.Io) ?Response {
    while (true) {
        owner.lock();
        const pending = &owner.pending.?;
        const remaining = remainingMs(pending.deadline);
        if (pending.response != null or owner.closing or remaining == null) {
            const response = pending.response orelse if (owner.closing) Response{ .code = .closing } else null;
            owner.pending = null;
            owner.unlock();
            return response;
        }
        owner.unlock();
        std.Io.sleep(io, .fromMilliseconds(@intCast(@min(25, remaining.?))), .awake) catch {};
    }
}

/// Called on the host's serial queue with one NUL-prefixed UTF-8 field per URL.
pub fn deliverSystemOpen(fields: [*]const u8, len: usize, received_ms: u64) callconv(.c) void {
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const limit = systemOpenLimit();
    const drops = postOpenFields(threaded.io(), fields[0..len], received_ms + hold_ms);
    if (drops.not_listening != 0) std.log.warn("dropped {d} system open item(s): core was not listening on " ++ source_name ++ " at timeout", .{drops.not_listening});
    if (drops.closing != 0) std.log.warn("dropped {d} system open item(s): app is shutting down", .{drops.closing});
    if (drops.queue_full != 0) std.log.warn("dropped {d} system open item(s): launch queue full", .{drops.queue_full});
    if (drops.too_large != 0) std.log.warn("dropped {d} system open item(s): field exceeds the {d}-byte record limit", .{ drops.too_large, limit });
}

const OpenDrops = struct {
    closing: usize = 0,
    not_listening: usize = 0,
    queue_full: usize = 0,
    too_large: usize = 0,

    fn post(self: *OpenDrops, io: std.Io, record: []const u8, count: usize, deadline: u64) void {
        if (count == 0) return;
        switch (deliverToCore(io, .{ .base = record }, deadline, null).?.code) {
            .accepted => {},
            .closing => self.closing += count,
            .not_listening => self.not_listening += count,
            .queue_full => self.queue_full += count,
            .too_large => {
                // A confirm-mode system record needs one extra byte. Split a
                // full batch at its last field, or drop the one oversized item.
                if (count == 1) {
                    self.too_large += 1;
                } else {
                    const last = std.mem.lastIndexOfScalar(u8, record, 0).?;
                    self.post(io, record[0..last], count - 1, deadline);
                    self.post(io, record[last..], 1, deadline);
                }
            },
            else => unreachable,
        }
    }
};

fn systemOpenLimit() usize {
    owner.lock();
    defer owner.unlock();
    return if (owner.page != null) max_launch_bytes else legacy_limit;
}

fn postOpenFields(io: std.Io, fields: []const u8, deadline: u64) OpenDrops {
    const limit = systemOpenLimit();
    var drops: OpenDrops = .{};
    var start: usize = 0;
    var count: usize = 0;
    var pos: usize = 0;
    while (pos < fields.len) {
        std.debug.assert(fields[pos] == 0);
        const end = std.mem.indexOfScalarPos(u8, fields, pos + 1, 0) orelse fields.len;
        if (end - start > limit) {
            drops.post(io, fields[start..pos], count, deadline);
            start = pos;
            count = 0;
        }
        if (end - pos > limit) {
            drops.too_large += 1;
            start = end;
        } else {
            count += 1;
        }
        pos = end;
    }
    drops.post(io, fields[start..], count, deadline);
    return drops;
}

fn currentHandle() ?effects.ChannelHandle {
    owner.lock();
    defer owner.unlock();
    return owner.handle;
}

fn forgetHandle(handle: effects.ChannelHandle) void {
    owner.lock();
    defer owner.unlock();
    const current = owner.handle orelse return;
    if (current.shared == handle.shared and current.generation == handle.generation) owner.handle = null;
}

const CoreSink = struct {
    io: std.Io,

    fn sink(self: *CoreSink) Sink {
        return .{ .context = self, .deliver_fn = deliver };
    }

    fn deliver(context: *anyopaque, launch: Launch, deadline: u64) ?Response {
        const self: *CoreSink = @ptrCast(@alignCast(context));
        owner.lock();
        if (!owner.closing) owner.active_reply = .{ .io = self.io, .deadline = deadline };
        owner.unlock();
        return deliverToCore(self.io, launch, launch.hold_deadline orelse deadline, deadline);
    }

    fn finish(self: *CoreSink) void {
        owner.lock();
        defer owner.unlock();
        if (owner.active_reply == null) return;
        owner.active_reply = null;
        if (owner.closing) owner.reply_finished.set(self.io);
    }
};

/// Leads every request so a stray client cannot pass for a launch.
const info_magic = "NSL3";
const request_magic = "NSL2";
const legacy_magic = "NSL1";
// NSL4 keeps transport-only metadata outside the application record:
// magic | absolute deadline (u64 LE) | payload length (u32 LE) | token | NUL | launch.
const activation_magic = "NSL4";
const max_activation_bytes = max_launch_bytes;
const nsl4_header_len = 4 + @sizeOf(u64) + @sizeOf(u32);
const request_capacity = nsl4_header_len + max_activation_bytes + 1 + max_launch_bytes;
const deadline_tag = 0xff;
const deadline_header_len = 1 + @sizeOf(u64);
const reply_grace_ms: u64 = 250;
const confirmation_grace_ms: u64 = 2000;

const Protocol = enum { probe4, nsl4, nsl3, nsl2, nsl1 };

fn frameSize(protocol: Protocol, launch: Launch) usize {
    return switch (protocol) {
        .probe4 => 4,
        .nsl4 => nsl4_header_len + 1 + launch.activation_token.len + @min(max_launch_bytes, launch.encodedSize(true)),
        else => 4 + legacy_limit,
    };
}

fn encodeRequest(out: []u8, protocol: Protocol, launch: Launch, deadline: u64) []u8 {
    out[0..4].* = switch (protocol) {
        .probe4, .nsl4 => activation_magic.*,
        .nsl3 => info_magic.*,
        .nsl2 => request_magic.*,
        .nsl1 => legacy_magic.*,
    };
    var at: usize = 4;
    if (protocol == .probe4) return out[0..at];
    if (protocol == .nsl4) {
        std.mem.writeInt(u64, out[at..][0..8], deadline, .little);
        at = nsl4_header_len;
        @memcpy(out[at..][0..launch.activation_token.len], launch.activation_token);
        at += launch.activation_token.len;
        out[at] = 0;
        at += 1;
        const body = launch.write(out[at..][0..@min(out.len - at, max_launch_bytes)], true);
        const end = at + body.len;
        std.mem.writeInt(u32, out[12..16], @intCast(end - nsl4_header_len), .little);
        return out[0..end];
    }
    if (protocol != .nsl1 and launch.base.len + deadline_header_len <= legacy_limit) {
        out[at] = deadline_tag;
        std.mem.writeInt(u64, out[at + 1 ..][0..8], deadline, .little);
        at += deadline_header_len;
    }
    const body = launch.write(out[at .. 4 + legacy_limit], protocol == .nsl3);
    return out[0 .. at + body.len];
}
const reply_capacity = 1 + max_reason_bytes;

fn remainingMs(deadline: u64) ?u64 {
    const now = clock.monotonicMs();
    return if (now >= deadline) null else deadline - now;
}

const Posix = struct {
    const c = std.c;
    const Address = c.sockaddr.un;
    const lock_name = ".native-sdk-instance.lock";
    const Digest = [Scope.digest_len]u8;

    fn env(name: [*:0]const u8) ?[]const u8 {
        return std.mem.span(c.getenv(name) orelse return null);
    }

    fn openLock(io: std.Io, scope: Scope) !std.Io.File {
        const dirs = @import("app_dirs");
        var buf: [app_data.max_dir_bytes]u8 = undefined;
        const path = switch (scope) {
            .root => |root| try dirs.join(dirs.currentPlatform(), &buf, &.{ root, app_data.layout.data }),
            .app => |id| try dirs.resolveOne(.{ .name = id }, dirs.currentPlatform(), .{
                .home = env("HOME"),
                .xdg_data_home = env("XDG_DATA_HOME"),
            }, .data, &buf),
        };
        var dir = try std.Io.Dir.cwd().createDirPathOpen(io, path, .{});
        defer dir.close(io);
        const fd = try std.posix.openat(dir.handle, lock_name, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .CLOEXEC = true,
            .NOFOLLOW = true,
            .NONBLOCK = true,
        }, 0o600);
        return .{ .handle = fd, .flags = .{ .nonblocking = true } };
    }

    const DescriptorStat = if (builtin.os.tag == .linux) std.os.linux.Statx else c.Stat;

    fn descriptorStat(fd: c_int) !DescriptorStat {
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            var stat: linux.Statx = undefined;
            const fields: linux.STATX = .{ .TYPE = true, .MODE = true, .UID = true, .INO = true, .NLINK = true };
            if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, fields, &stat)) != .SUCCESS) return error.StatFailed;
            const required: u32 = @bitCast(fields);
            if (@as(u32, @bitCast(stat.mask)) & required != required) return error.StatFailed;
            return stat;
        }
        var stat: c.Stat = undefined;
        if (c.fstat(fd, &stat) != 0) return error.StatFailed;
        return stat;
    }

    fn verifyLock(stat: DescriptorStat, uid: c.uid_t) !void {
        if (!std.posix.S.ISREG(stat.mode) or stat.nlink != 1 or stat.uid != uid) return error.InvalidLockFile;
    }

    fn lockDigest(lock: std.Io.File, uid: c.uid_t) !Digest {
        var stat = try descriptorStat(lock.handle);
        try verifyLock(stat, uid);
        // exFAT can report 0700 for a file created with 0600. Only group
        // or other access needs repair on the verified descriptor.
        if (stat.mode & 0o077 != 0) {
            if (c.fchmod(lock.handle, 0o600) != 0) return error.InvalidLockFile;
            stat = try descriptorStat(lock.handle);
            try verifyLock(stat, uid);
            if (stat.mode & 0o077 != 0) return error.InvalidLockFile;
        }
        const device: u64 = if (builtin.os.tag == .linux)
            @as(u64, stat.dev_major) << 32 | stat.dev_minor
        else
            @as(u32, @bitCast(stat.dev));
        const key = [2]u64{ device, stat.ino };
        return endpointDigest("lock", std.mem.asBytes(&key), std.mem.asBytes(&uid));
    }

    fn socketAddress(dir: []const u8, digest: Digest) !Address {
        var addr: Address = .{ .path = @splat(0) };
        _ = try std.fmt.bufPrintZ(&addr.path, "{s}/native-sdk-{x}.sock", .{ std.mem.trimEnd(u8, dir, "/"), &digest });
        return addr;
    }

    fn darwinSocketAddress(dir: []const u8, digest: Digest) !Address {
        if (socketAddress(dir, digest)) |addr| return addr else |_| {}
        // Container temp directories can leave less room than the old
        // basename. Keep every digest bit while dropping its decoration.
        const encoder = std.base64.url_safe_no_pad.Encoder;
        var name: [encoder.calcSize(Scope.digest_len)]u8 = undefined;
        var addr: Address = .{ .path = @splat(0) };
        _ = try std.fmt.bufPrintZ(&addr.path, "{s}/{s}", .{ std.mem.trimEnd(u8, dir, "/"), encoder.encode(&name, &digest) });
        return addr;
    }

    fn privateDirectoryStat(io: std.Io, path: []const u8, uid: c.uid_t) ?DescriptorStat {
        if (!std.fs.path.isAbsolute(path)) return null;
        var dir = std.Io.Dir.cwd().openDir(io, path, .{ .follow_symlinks = false }) catch return null;
        defer dir.close(io);
        const stat = descriptorStat(dir.handle) catch return null;
        return if (stat.uid == uid and stat.mode & 0o777 == 0o700) stat else null;
    }

    fn privateDirectory(io: std.Io, path: []const u8, uid: c.uid_t) bool {
        return privateDirectoryStat(io, path, uid) != null;
    }

    fn darwinTempEndpoint(io: std.Io, path: []const u8, digest: Digest, uid: c.uid_t) !Address {
        const dir = privateDirectoryStat(io, path, uid) orelse return error.UnsafeRuntimeDirectory;
        if (socketAddress(path, digest)) |addr| return addr else |_| {}
        return darwinVolumeAddress(io, dir, digest, uid) catch darwinSocketAddress(path, digest);
    }

    fn darwinVolumeAddress(io: std.Io, dir: DescriptorStat, digest: Digest, uid: c.uid_t) !Address {
        // volfs names the same container directory independently of its path length.
        // Publish the ordinary digest basename so existing launchers can verify it.
        var buffer: [48]u8 = undefined;
        const alias = try std.fmt.bufPrint(&buffer, "/.vol/{d}/{d}", .{ @as(u32, @bitCast(dir.dev)), dir.ino });
        const resolved = privateDirectoryStat(io, alias, uid) orelse return error.UnsafeRuntimeDirectory;
        if (dir.dev != resolved.dev or dir.ino != resolved.ino) return error.UnsafeRuntimeDirectory;
        return socketAddress(alias, digest);
    }

    fn endpoint(io: std.Io, digest: Digest, uid: c.uid_t) !Address {
        return endpointWithDirectory(io, digest, uid, env(if (builtin.os.tag == .macos) "TMPDIR" else "XDG_RUNTIME_DIR"));
    }

    extern "c" fn confstr(name: c_int, buf: [*]u8, len: usize) usize;

    fn darwinTemp(buffer: []u8) ?[]const u8 {
        const n = confstr(65537, buffer.ptr, buffer.len); // _CS_DARWIN_USER_TEMP_DIR
        return if (n > 1 and n <= buffer.len) buffer[0 .. n - 1] else null;
    }

    fn endpointWithDirectory(io: std.Io, digest: Digest, uid: c.uid_t, directory: ?[]const u8) !Address {
        if (directory) |path| {
            if (privateDirectory(io, path, uid)) {
                if (socketAddress(path, digest)) |addr| return addr else |_| {}
            }
        }
        if (builtin.os.tag == .macos) {
            var buffer: [std.fs.max_path_bytes]u8 = undefined;
            if (darwinTemp(&buffer)) |path| {
                if (darwinTempEndpoint(io, path, digest, uid)) |addr| return addr else |_| {}
            }
        }
        // The environment can be absent, shared, or longer than sun_path.
        var fallback: [48]u8 = undefined;
        const path = try std.fmt.bufPrint(&fallback, "/tmp/native-sdk-{d}", .{uid});
        std.Io.Dir.cwd().createDir(io, path, .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        if (!privateDirectory(io, path, uid)) return error.UnsafeRuntimeDirectory;
        return socketAddress(path, digest);
    }

    /// Only accept a complete record for this lock, including after a profile
    /// was copied or the previous owner's runtime directory was removed.
    fn publishedEndpoint(io: std.Io, lock: std.Io.File, digest: Digest, uid: c.uid_t) !?Address {
        var record: Address = .{ .path = undefined };
        if (try lock.readPositional(io, &.{&record.path}, 0) != record.path.len) return null;
        const path = std.mem.sliceTo(&record.path, 0);
        const dir = std.fs.path.dirname(path) orelse return null;
        const addr = (if (builtin.os.tag == .macos) darwinSocketAddress(dir, digest) else socketAddress(dir, digest)) catch return null;
        if (!std.mem.eql(u8, &addr.path, &record.path) or !privateDirectory(io, dir, uid)) return null;
        return addr;
    }

    fn startListener(io: std.Io, lock: std.Io.File, uid: c.uid_t) !void {
        // macOS exFAT assigns a different inode when an empty file gets its
        // first cluster. Allocate it under the data lock before naming the socket.
        errdefer lock.setLength(io, 0) catch {};
        if (try lock.length(io) == 0) try lock.writePositionalAll(io, &.{0}, 0);
        const digest = try lockDigest(lock, uid);
        const addr = try endpoint(io, digest, uid);
        if (try publishedEndpoint(io, lock, digest, uid)) |old| {
            // A retired runtime directory need not remain writable.
            if (!std.mem.eql(u8, &old.path, &addr.path)) removeStaleSocket(io, &old) catch {};
        }
        // Publish before binding so a crash cannot strand an unrecorded socket.
        // Contenders retry a missing listener while the kernel lock is held.
        try lock.writePositionalAll(io, &addr.path, 0);
        const server = try listen(io, &addr);
        errdefer _ = c.close(server);
        errdefer std.Io.Dir.cwd().deleteFile(io, std.mem.sliceTo(&addr.path, 0)) catch {};
        const listener = std.Thread.spawn(.{}, listenMain, .{server}) catch return error.ListenerThreadFailed;
        listener.detach();
    }

    fn claimScope(io: std.Io, gpa: std.mem.Allocator, args: std.process.Args, scope: Scope, version: []const u8) !Claim {
        const deadline = clock.monotonicMs() + notify_timeout_ms;
        const uid = c.geteuid();
        // On macOS concurrent O_CREAT opens of a new lock file can transiently
        // return ENOENT even when the parent directory is already open.
        const lock = while (remainingMs(deadline) != null) {
            break openLock(io, scope) catch |err| switch (err) {
                error.FileNotFound => {
                    try std.Io.sleep(io, .fromMilliseconds(10), .awake);
                    continue;
                },
                else => return err,
            };
        } else return error.InstanceLockUnavailable;
        var held_for_process = false;
        defer if (!held_for_process) lock.close(io);
        var launch_buffer: [max_launch_bytes]u8 = undefined;
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        var launch: ?Launch = null;
        var initial_token: ?[]u8 = null;
        defer if (initial_token) |bytes| gpa.free(bytes);
        var attempt: Handoff = .{};
        var closing_socket: ?SocketIdentity = null;
        while (remainingMs(deadline) != null) {
            // A contender may have seen the empty inode before the owner's first write.
            const digest = try lockDigest(lock, uid);
            if (try lock.tryLock(io, .exclusive)) {
                startListener(io, lock, uid) catch |err| return .{ .standalone = switch (err) {
                    error.ListenerThreadFailed => "the launch listener thread could not start",
                    else => "the instance endpoint could not be created",
                } };
                // Never unlink the lock file: a waiting process already has
                // this inode open. Closing the fd at process exit releases it.
                held_for_process = true;
                owner.lock();
                owner.owned = true;
                owner.unlock();
                return .primary;
            }
            if (launch == null) {
                launch = encodeCurrentLaunch(io, gpa, args, &launch_buffer, version, &path_buffer) orelse return .{ .secondary = .too_large };
                if (comptime builtin.os.tag == .linux) {
                    initial_token = initialActivationToken(io, gpa) catch null;
                    launch.?.activation_token = initial_token orelse activationToken(env("XDG_ACTIVATION_TOKEN"), env("DESKTOP_STARTUP_ID"));
                }
            }
            if (publishedEndpoint(io, lock, digest, uid) catch null) |addr| {
                const socket = socketIdentity(io, &addr);
                if (closing_socket == null or (socket != null and !std.meta.eql(closing_socket.?, socket.?))) {
                    attempt.closing = false;
                    const outcome = notifyOwner(&addr, launch.?, deadline, attempt.wireProtocol(launch.?));
                    if (attempt.observe(outcome)) |result| return .{ .secondary = result };
                    if (attempt.closing) closing_socket = socket;
                }
            }
            std.Io.sleep(io, .fromMilliseconds(if (attempt.closing) 25 else 10), .awake) catch {};
        }
        return .{ .secondary = attempt.timeout() };
    }

    const SocketIdentity = struct { inode: std.Io.File.INode, changed: std.Io.Timestamp };

    fn socketIdentity(io: std.Io, addr: *const Address) ?SocketIdentity {
        const stat = std.Io.Dir.cwd().statFile(io, std.mem.sliceTo(&addr.path, 0), .{ .follow_symlinks = false }) catch return null;
        return .{ .inode = stat.inode, .changed = stat.ctime };
    }

    fn newSocket(nonblocking: bool) !c_int {
        const fd = if (builtin.os.tag == .linux)
            c.socket(c.AF.UNIX, c.SOCK.STREAM | c.SOCK.CLOEXEC | @as(u32, if (nonblocking) c.SOCK.NONBLOCK else 0), 0)
        else
            c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
        if (fd < 0) return error.SocketFailed;
        errdefer _ = c.close(fd);
        if (builtin.os.tag == .macos) {
            try closeOnExec(fd);
            const flags: c_int = @bitCast(@as(c.O, .{ .NONBLOCK = nonblocking }));
            if (c.fcntl(fd, c.F.SETFL, flags) < 0) return error.SocketFailed;
        }
        return fd;
    }

    fn closeOnExec(fd: c_int) !void {
        if (c.fcntl(fd, c.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)) < 0) return error.SocketFailed;
    }

    /// Called under the data lock. Only its holder may replace a stale socket.
    fn removeStaleSocket(io: std.Io, addr: *const Address) !void {
        const path = std.mem.sliceTo(&addr.path, 0);
        const cwd = std.Io.Dir.cwd();
        if (cwd.statFile(io, path, .{ .follow_symlinks = false })) |stat| {
            if (stat.kind != .unix_domain_socket) return error.UnexpectedEndpoint;
            try cwd.deleteFile(io, path);
        } else |err| if (err != error.FileNotFound) return err;
    }

    fn listen(io: std.Io, addr: *const Address) !c_int {
        try removeStaleSocket(io, addr);
        const fd = try newSocket(false);
        errdefer _ = c.close(fd);
        if (c.bind(fd, @ptrCast(addr), @sizeOf(Address)) != 0) return error.BindFailed;
        errdefer std.Io.Dir.cwd().deleteFile(io, std.mem.sliceTo(&addr.path, 0)) catch {};
        if (c.chmod(@ptrCast(&addr.path), 0o600) != 0) return error.SocketFailed;
        if (c.listen(fd, 16) != 0) return error.SocketFailed;
        return fd;
    }

    extern "c" fn getpeereid(fd: c_int, uid: *c.uid_t, gid: *c.gid_t) c_int;

    fn trustedPeer(fd: c_int, uid: c.uid_t) bool {
        if (builtin.os.tag == .macos) {
            var peer: c.uid_t = undefined;
            var group: c.gid_t = undefined;
            return getpeereid(fd, &peer, &group) == 0 and peer == uid;
        }
        var cred: extern struct { pid: c.pid_t, uid: c.uid_t, gid: c.gid_t } = undefined;
        var len: c.socklen_t = @sizeOf(@TypeOf(cred));
        return c.getsockopt(fd, c.SOL.SOCKET, c.SO.PEERCRED, &cred, &len) == 0 and len == @sizeOf(@TypeOf(cred)) and cred.uid == uid;
    }

    // Use a single absolute deadline even across signal interruptions,
    // partial transfers, and a full listen backlog.
    fn waitReady(fd: c_int, events: i16, deadline: u64) TransferError!void {
        var pollfd: c.pollfd = .{ .fd = fd, .events = events, .revents = 0 };
        while (remainingMs(deadline)) |ms| {
            const rc = c.poll(@ptrCast(&pollfd), 1, @intCast(ms));
            if (rc > 0) return;
            if (rc == 0) return error.Timeout;
            if (c.errno(rc) != .INTR) return error.Failed;
        }
        return error.Timeout;
    }

    fn readSome(fd: c_int, buf: []u8, deadline: u64) TransferError!usize {
        while (true) {
            try waitReady(fd, c.POLL.IN, deadline);
            const rc = c.recv(fd, buf.ptr, buf.len, c.MSG.DONTWAIT);
            switch (c.errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR, .AGAIN => continue,
                else => return error.Failed,
            }
        }
    }

    fn writeAll(fd: c_int, bytes: []const u8, deadline: u64) TransferError!void {
        var pending = bytes;
        while (pending.len != 0) {
            try waitReady(fd, c.POLL.OUT, deadline);
            const rc = c.send(fd, pending.ptr, pending.len, c.MSG.DONTWAIT | c.MSG.NOSIGNAL);
            switch (c.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return error.Failed;
                    pending = pending[@intCast(rc)..];
                },
                .INTR, .AGAIN => continue,
                else => return error.Failed,
            }
        }
    }

    fn notifyOwner(addr: *const Address, launch: Launch, deadline: u64, protocol: Protocol) NotifyOutcome {
        if (protocol != .probe4 and protocol != .nsl4 and launch.base.len > legacy_limit) return .{ .result = .too_large };
        const failed: NotifyOutcome = .{ .result = .ipc_failed };
        const fd = newSocket(true) catch return failed;
        defer _ = c.close(fd);
        switch (c.errno(c.connect(fd, @ptrCast(addr), @sizeOf(Address)))) {
            .SUCCESS => {},
            .NOENT, .CONNREFUSED, .AGAIN, .INTR => return .vanished,
            .INPROGRESS => {
                waitReady(fd, c.POLL.OUT, deadline) catch |err| return .{ .result = ioFailure(err) };
                var status: c_int = undefined;
                var len: c.socklen_t = @sizeOf(c_int);
                if (c.getsockopt(fd, c.SOL.SOCKET, c.SO.ERROR, &status, &len) != 0) return failed;
                if (status == @intFromEnum(c.E.CONNREFUSED)) return .vanished;
                if (status != 0) return failed;
            },
            else => return failed,
        }
        if (!trustedPeer(fd, c.geteuid())) return failed;
        const request = std.heap.page_allocator.alloc(u8, frameSize(protocol, launch)) catch return .{ .result = .ipc_failed };
        defer std.heap.page_allocator.free(request);
        writeAll(fd, encodeRequest(request, protocol, launch, deadline), deadline) catch |err| return .{ .result = ioFailure(err) };
        if (c.shutdown(fd, c.SHUT.WR) != 0) return failed;
        var reply: [reply_capacity + 1]u8 = undefined;
        var n: usize = 0;
        while (n < reply.len) {
            const count = readSome(fd, reply[n..], deadline + reply_grace_ms) catch |err| return .{ .result = ioFailure(err) };
            if (count == 0) break;
            n += count;
        }
        if (n == 0 and remainingMs(deadline) == null) return .{ .result = .not_responding };
        return handoffResponse(protocol, reply[0..n]);
    }

    fn listenMain(server: c_int) void {
        var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
        defer threaded.deinit();
        var core: CoreSink = .{ .io = threaded.io() };
        while (true) {
            const fd = if (builtin.os.tag == .linux) c.accept4(server, null, null, c.SOCK.CLOEXEC) else c.accept(server, null, null);
            if (fd < 0) {
                std.Io.sleep(core.io, .fromMilliseconds(25), .awake) catch {};
                continue;
            }
            defer core.finish();
            defer _ = c.close(fd);
            if (builtin.os.tag == .macos) closeOnExec(fd) catch continue;
            if (!trustedPeer(fd, c.geteuid())) continue;
            const deadline = clock.monotonicMs() + notify_timeout_ms;
            const reply = (readRequest(fd, core.sink(), deadline) catch continue) orelse continue;
            var out: [reply_capacity]u8 = undefined;
            writeAll(fd, reply.encode(&out), deadline + reply_grace_ms) catch continue;
        }
    }

    fn readRequest(fd: c_int, sink: Sink, deadline: u64) TransferError!?Response {
        var small: [4 + legacy_limit + 1]u8 = undefined;
        var request: []u8 = &small;
        defer if (request.ptr != &small) std.heap.page_allocator.free(request);
        var n: usize = 0;
        while (n < request.len) {
            const read = try readSome(fd, request[n..], deadline);
            if (read == 0) return answer(request[0..n], sink, deadline);
            n += read;
            if (n == small.len and request.ptr == &small) {
                request = std.heap.page_allocator.alloc(u8, request_capacity + 1) catch return error.Failed;
                @memcpy(request[0..n], &small);
            }
        }
        return .{ .code = .too_large };
    }
};

fn claimWindows(io: std.Io, gpa: std.mem.Allocator, args: std.process.Args, scope: Scope, version: []const u8) Claim {
    if (comptime !is_windows) unreachable;
    var identity: Identity = undefined;
    if (!identity.loadCurrent()) return .{ .standalone = "the current user's identity is unavailable" };
    var name_buffer: [pipe_name_capacity:0]u16 = undefined;
    const name = endpointName(&name_buffer, identity.session, identity.sidText(), scope);
    var security: Security = undefined;
    if (!security.init(identity.sidText())) return .{ .standalone = "the instance endpoint's security descriptor could not be built" };
    defer security.deinit();

    var launch_buffer: [max_launch_bytes]u8 = undefined;
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var launch: ?Launch = null;
    const deadline = clock.monotonicMs() + notify_timeout_ms;
    var attempt: Handoff = .{};
    var closing_process: ?win.HANDLE = null;
    defer if (closing_process) |process| {
        _ = win.CloseHandle(process);
    };
    while (remainingMs(deadline) != null) {
        switch (createEndpoint(name, &security.attributes)) {
            .owned => |pipe| {
                owner.lock();
                owner.owned = true;
                owner.unlock();
                const listener = std.Thread.spawn(.{}, listenerMain, .{pipe}) catch {
                    owner.lock();
                    owner.owned = false;
                    owner.unlock();
                    _ = win.CloseHandle(pipe);
                    return .{ .standalone = "the launch listener thread could not start" };
                };
                listener.detach();
                return .primary;
            },
            .taken => {},
            .failed => return .{ .standalone = "the instance endpoint could not be created" },
        }
        if (closing_process) |process| {
            // Keep trying FIRST_PIPE_INSTANCE. If another waiting launcher
            // wins it, notify that new process once the old one is gone.
            if (win.WaitForSingleObject(process, 25) == win.WAIT_TIMEOUT) continue;
            _ = win.CloseHandle(process);
            closing_process = null;
            attempt.closing = false;
        }
        if (launch == null) launch = encodeCurrentLaunch(io, gpa, args, &launch_buffer, version, &path_buffer) orelse return .{ .secondary = .too_large };
        if (attempt.observe(notify(name, launch.?, deadline, attempt.wireProtocol(launch.?), &closing_process))) |result| return .{ .secondary = result };
        if (attempt.closing) std.Io.sleep(io, .fromMilliseconds(25), .awake) catch {};
    }
    return .{ .secondary = attempt.timeout() };
}

/// The initial launch uses the same argument filter and byte layout as
/// process handoff. The caller owns the backing storage.
pub fn currentLaunch(io: std.Io, gpa: std.mem.Allocator, args: std.process.Args, buffer: []u8) ?[]const u8 {
    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_len = std.Io.Dir.cwd().realPathFile(io, ".", &cwd_buffer) catch 0;
    var writer: LaunchWriter = .init(buffer, cwd_buffer[0..cwd_len]);
    var iterator = std.process.Args.Iterator.initAllocator(args, gpa) catch return null;
    defer iterator.deinit();
    _ = iterator.next();
    var filter: app_data.ArgumentFilter = .{};
    while (iterator.next()) |argument| {
        if (filter.keep(argument)) writer.addArgument(argument);
    }
    return writer.bytes();
}

fn encodeCurrentLaunch(io: std.Io, gpa: std.mem.Allocator, args: std.process.Args, buffer: []u8, version: []const u8, path_buffer: []u8) ?Launch {
    const base = currentLaunch(io, gpa, args, buffer) orelse return null;
    var plain: Launch = .{ .base = base };
    if (version.len == 0) return plain;
    const path = executablePath(io, path_buffer) orelse return plain;
    plain.info = .{ .version = version, .executable_path = path };
    return plain;
}

// GTK removes these variables before main. procfs exposes the initial
// environment as a stream even though stat reports a zero-length file.
fn initialActivationToken(io: std.Io, gpa: std.mem.Allocator) !?[]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, "/proc/self/environ", .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    const bytes = try reader.interface.allocRemaining(gpa, .limited(8 * 1024 * 1024));
    defer gpa.free(bytes);
    var xdg: ?[]const u8 = null;
    var startup: ?[]const u8 = null;
    var fields = std.mem.tokenizeScalar(u8, bytes, 0);
    while (fields.next()) |entry| {
        if (std.mem.cutPrefix(u8, entry, "XDG_ACTIVATION_TOKEN=")) |value| xdg = value;
        if (std.mem.cutPrefix(u8, entry, "DESKTOP_STARTUP_ID=")) |value| startup = value;
    }
    const token = activationToken(xdg, startup);
    return if (token.len == 0) null else try gpa.dupe(u8, token);
}

fn activationToken(xdg: ?[]const u8, startup_id: ?[]const u8) []const u8 {
    for ([_]?[]const u8{ xdg, startup_id }) |candidate| {
        if (candidate) |token| if (token.len > 0 and token.len <= max_activation_bytes) return token;
    }
    return "";
}

fn executablePath(io: std.Io, out: []u8) ?[]const u8 {
    if (comptime is_windows) {
        var wide: [std.os.windows.PATH_MAX_WIDE]u16 = undefined;
        const n = win.GetModuleFileNameW(null, &wide, wide.len);
        if (n == 0 or n == wide.len or std.unicode.calcWtf8Len(wide[0..n]) > out.len) return null;
        return out[0..std.unicode.wtf16LeToWtf8(out, wide[0..n])];
    }
    // Zig resolves _NSGetExecutablePath on macOS and reads /proc/self/exe
    // on Linux. A full readlink buffer may hold a truncated path.
    const n = std.process.executablePath(io, out) catch return null;
    if (n == 0 or n >= out.len) return null;
    if (comptime builtin.os.tag == .linux) return launcherPath(out[0..n], Posix.env("APPIMAGE"), Posix.env("APPDIR"));
    return out[0..n];
}

/// The path that names a launch on Linux. The AppImage runtime mounts the
/// image, sets `APPDIR` to the mount and `APPIMAGE` to the file the user
/// started, and runs the app from inside the mount, which goes away when
/// the launcher exits. A launcher inside `APPDIR` therefore reports the
/// AppImage file; anything else, including a process that only inherited
/// the variables from an AppImage that started it, reports `executable`.
/// The GTK host's `native_sdk_launch_path` applies the same rule.
fn launcherPath(executable: []const u8, appimage: ?[]const u8, appdir: ?[]const u8) []const u8 {
    const image = appimage orelse return executable;
    var mount = appdir orelse return executable;
    if (!std.fs.path.isAbsolutePosix(image) or !std.fs.path.isAbsolutePosix(mount)) return executable;
    while (mount.len > 1 and mount[mount.len - 1] == '/') mount = mount[0 .. mount.len - 1];
    // "/" is no AppImage mount: every path would lie under it.
    if (mount.len == 1) return executable;
    if (!std.mem.startsWith(u8, executable, mount) or executable.len <= mount.len or executable[mount.len] != '/') return executable;
    return image;
}

fn listenerMain(pipe: win.HANDLE) void {
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    var core_sink: CoreSink = .{ .io = threaded.io() };
    const sink = core_sink.sink();
    while (true) {
        serveNext(pipe, sink);
        core_sink.finish();
    }
}

const CreateResult = union(enum) {
    owned: win.HANDLE,
    /// Another process holds the name.
    taken,
    failed: u32,
};

/// One pipe instance, so the name exists exactly while the owner lives.
fn createEndpoint(name: [*:0]const u16, attributes: ?*win.SECURITY_ATTRIBUTES) CreateResult {
    if (comptime !is_windows) unreachable;
    const pipe = win.CreateNamedPipeW(
        name,
        win.PIPE_ACCESS_DUPLEX | win.FILE_FLAG_FIRST_PIPE_INSTANCE,
        win.PIPE_TYPE_MESSAGE | win.PIPE_READMODE_MESSAGE | win.PIPE_WAIT | win.PIPE_REJECT_REMOTE_CLIENTS,
        1,
        reply_capacity,
        4 + legacy_limit,
        0,
        attributes,
    );
    if (pipe != win.INVALID_HANDLE_VALUE) return .{ .owned = pipe };
    const err = lastError();
    if (err == win.ERROR_ACCESS_DENIED or err == win.ERROR_PIPE_BUSY) return .taken;
    return .{ .failed = err };
}

/// Serves one client on the owner's pipe: read one launch, hand it to the
/// sink, reply with the sink's answer.
fn serveNext(pipe: win.HANDLE, sink: Sink) void {
    if (comptime !is_windows) unreachable;
    if (win.ConnectNamedPipe(pipe, null) == 0) {
        const err = lastError();
        if (err != win.ERROR_PIPE_CONNECTED) {
            _ = win.DisconnectNamedPipe(pipe);
            // A client that left before we connected is routine; any
            // other failure backs off so the loop cannot spin.
            if (err != win.ERROR_NO_DATA) win.Sleep(50);
            return;
        }
    }
    defer _ = win.DisconnectNamedPipe(pipe);
    var small: [4 + legacy_limit]u8 = undefined;
    var request: []u8 = &small;
    defer if (request.ptr != &small) std.heap.page_allocator.free(request);
    var total: usize = 0;
    const deadline = clock.monotonicMs() + notify_timeout_ms;
    const reply: Response = while (true) {
        var read: win.DWORD = 0;
        const chunk = request[total..];
        const ok = win.ReadFile(pipe, chunk.ptr, @intCast(chunk.len), &read, null);
        total += read;
        if (ok != 0) break answer(request[0..total], sink, deadline) orelse return;
        if (lastError() != win.ERROR_MORE_DATA or read == 0) return;
        if (total == request_capacity) {
            drainMessage(pipe);
            break .{ .code = .too_large };
        }
        if (request.ptr == &small) {
            request = std.heap.page_allocator.alloc(u8, request_capacity) catch return;
            @memcpy(request[0..total], small[0..total]);
        }
    };
    var buffer: [reply_capacity]u8 = undefined;
    const out = reply.encode(&buffer);
    var written: win.DWORD = 0;
    if (win.WriteFile(pipe, out.ptr, @intCast(out.len), &written, null) == 0) return;
    // Disconnecting discards unread data: wait until the client has the
    // reply.
    _ = win.FlushFileBuffers(pipe);
}

fn answer(request: []const u8, sink: Sink, deadline: u64) ?Response {
    if (std.mem.startsWith(u8, request, activation_magic)) {
        if (request.len == 4) return .{ .code = .nsl4_ready };
        if (request.len <= nsl4_header_len or
            std.mem.readInt(u32, request[12..16], .little) != request.len - nsl4_header_len) return .{ .code = .bad_request };
        const expires = @min(deadline, std.mem.readInt(u64, request[4..12], .little));
        if (remainingMs(expires) == null) return null;
        const end = std.mem.indexOfScalarPos(u8, request, nsl4_header_len, 0) orelse return .{ .code = .bad_request };
        if (end - nsl4_header_len > max_activation_bytes or request.len - end - 1 > max_launch_bytes) return .{ .code = .too_large };
        var record = Launch.decode(request[end + 1 ..]) catch return .{ .code = .bad_request };
        record.activation_token = request[nsl4_header_len..end];
        return sink.deliver(record, expires);
    }
    const legacy = std.mem.startsWith(u8, request, legacy_magic);
    const has_info = std.mem.startsWith(u8, request, info_magic);
    if (!has_info and !legacy and !std.mem.startsWith(u8, request, request_magic)) return .{ .code = .bad_request };
    var launch = request[request_magic.len..];
    if (launch.len > legacy_limit) return .{ .code = .too_large };
    var expires = deadline;
    var hold_deadline: ?u64 = deadline -| (notify_timeout_ms - hold_ms);
    if (!legacy and launch.len != 0 and launch[0] == deadline_tag) {
        if (launch.len < deadline_header_len) return .{ .code = .bad_request };
        expires = @min(deadline, std.mem.readInt(u64, launch[1..9], .little));
        if (remainingMs(expires) == null) return null;
        hold_deadline = null;
        launch = launch[deadline_header_len..];
    }
    var record: Launch = if (has_info) Launch.decode(launch) catch return .{ .code = .bad_request } else .{ .base = launch };
    record.limit = legacy_limit;
    record.hold_deadline = hold_deadline;
    const reply = sink.deliver(record, expires) orelse return null;
    if (legacy and (reply.code == .closing or reply.code == .rejected)) return .{ .code = .not_listening };
    return reply;
}

fn drainMessage(pipe: win.HANDLE) void {
    var scratch: [512]u8 = undefined;
    while (true) {
        var read: win.DWORD = 0;
        if (win.ReadFile(pipe, &scratch, scratch.len, &read, null) != 0) return;
        if (lastError() != win.ERROR_MORE_DATA) return;
    }
}

const NotifyOutcome = union(enum) {
    nsl4_ready,
    bad_request,
    result: NotifyResult,
    /// No endpoint exists under the name.
    vanished,
};

// Older listeners reject unknown magic before delivery. Only that explicit
// reply permits a downgrade: losing an ACK must never duplicate the launch.
const Handoff = struct {
    protocol: Protocol = .nsl4,
    verified_large_frame: bool = false,
    closing: bool = false,

    // An old stream listener may close after reading just 4101 bytes. Ask
    // with a magic-only, non-delivering frame before sending anything larger.
    fn wireProtocol(self: Handoff, launch: Launch) Protocol {
        if (self.protocol == .nsl4 and !self.verified_large_frame and frameSize(.nsl4, launch) > 4 + legacy_limit) return .probe4;
        return self.protocol;
    }

    fn observe(self: *Handoff, outcome: NotifyOutcome) ?NotifyResult {
        switch (outcome) {
            .nsl4_ready => {
                if (self.verified_large_frame or self.protocol != .nsl4) return .ipc_failed;
                self.verified_large_frame = true;
            },
            .bad_request => {
                self.protocol = switch (self.protocol) {
                    .probe4 => unreachable,
                    .nsl4 => .nsl3,
                    .nsl3 => .nsl2,
                    .nsl2 => .nsl1,
                    .nsl1 => return .ipc_failed,
                };
            },
            .vanished => self.* = .{ .closing = self.closing },
            .result => |result| switch (result) {
                .closing => {
                    self.* = .{ .closing = true };
                },
                .not_responding => return self.timeout(),
                else => return result,
            },
        }
        return null;
    }

    fn timeout(self: Handoff) NotifyResult {
        return if (self.closing) .closing else .not_responding;
    }
};

fn handoffResponse(protocol: Protocol, bytes: []const u8) NotifyOutcome {
    const outcome = decodeResponse(bytes);
    if (outcome == .bad_request) return outcome;
    if ((outcome == .nsl4_ready) != (protocol == .probe4)) return .{ .result = .ipc_failed };
    return outcome;
}

fn decodeResponse(bytes: []const u8) NotifyOutcome {
    if (bytes.len == 0 or bytes.len > reply_capacity) return .{ .result = .ipc_failed };
    const code: Reply = @enumFromInt(bytes[0]);
    if (code != .rejected and bytes.len != 1) return .{ .result = .ipc_failed };
    if (code == .nsl4_ready) return .nsl4_ready;
    if (code == .bad_request) return .bad_request;
    return .{ .result = switch (code) {
        .accepted => .delivered,
        .not_listening => .not_listening,
        .queue_full => .queue_full,
        .too_large => .too_large,
        .closing => .closing,
        .rejected => rejected: {
            const reason = bytes[1..];
            if (!std.unicode.utf8ValidateSlice(reason)) break :rejected .ipc_failed;
            if (reason.len != 0) std.debug.print("{s}\n", .{reason});
            break :rejected .rejected;
        },
        else => .ipc_failed,
    } };
}

/// Hands one launch to the endpoint's owner and waits for its reply.
fn notify(name: [*:0]const u16, launch: Launch, deadline: u64, protocol: Protocol, closing_process: ?*?win.HANDLE) NotifyOutcome {
    if (comptime !is_windows) unreachable;
    if (protocol != .probe4 and protocol != .nsl4 and launch.base.len > legacy_limit) return .{ .result = .too_large };
    const pipe = connect: while (true) {
        const candidate = win.CreateFileW(name, win.GENERIC_READ | win.GENERIC_WRITE, 0, null, win.OPEN_EXISTING, win.FILE_FLAG_OVERLAPPED, null);
        if (candidate != win.INVALID_HANDLE_VALUE) break :connect candidate;
        switch (lastError()) {
            win.ERROR_FILE_NOT_FOUND => return .vanished,
            win.ERROR_PIPE_BUSY => {
                // The owner is serving another launch.
                const remaining = remainingMs(deadline) orelse return .{ .result = .not_responding };
                _ = win.WaitNamedPipeW(name, waitMs(remaining));
            },
            else => return .{ .result = .ipc_failed },
        }
    };
    defer _ = win.CloseHandle(pipe);
    return transact(pipe, launch, deadline, protocol, closing_process);
}

fn transact(pipe: win.HANDLE, launch: Launch, deadline: u64, protocol: Protocol, closing_process: ?*?win.HANDLE) NotifyOutcome {
    // A name squatted by another user, or by another session, gets nothing.
    if (!trustedEndpoint(pipe)) return .{ .result = .ipc_failed };
    var server_pid: win.DWORD = 0;
    if (win.GetNamedPipeServerProcessId(pipe, &server_pid) == 0) return .{ .result = .ipc_failed };
    // Lets the primary's window come to the front when its core shows
    // or focuses it; without this Windows only flashes the taskbar.
    _ = win.AllowSetForegroundWindow(server_pid);
    var mode: win.DWORD = win.PIPE_READMODE_MESSAGE;
    if (win.SetNamedPipeHandleState(pipe, &mode, null, null) == 0) return .{ .result = .ipc_failed };

    const request = std.heap.page_allocator.alloc(u8, frameSize(protocol, launch)) catch return .{ .result = .ipc_failed };
    defer std.heap.page_allocator.free(request);
    const bytes = encodeRequest(request, protocol, launch, deadline);
    const event = win.CreateEventW(null, 1, 0, null) orelse return .{ .result = .ipc_failed };
    defer _ = win.CloseHandle(event);
    _ = transfer(pipe, event, .write, bytes, deadline) catch |err| return .{ .result = ioFailure(err) };
    var reply: [reply_capacity]u8 = undefined;
    const read = transfer(pipe, event, .read, &reply, deadline + reply_grace_ms) catch |err| return .{ .result = if (remainingMs(deadline) == null) .not_responding else ioFailure(err) };
    const outcome = handoffResponse(protocol, reply[0..read]);
    if (outcome == .result and outcome.result == .closing) {
        if (closing_process) |process| process.* = win.OpenProcess(win.SYNCHRONIZE, 0, server_pid);
    }
    return outcome;
}

fn ioFailure(err: TransferError) NotifyResult {
    return switch (err) {
        error.Timeout => .not_responding,
        error.Failed => .ipc_failed,
    };
}

const TransferError = error{ Timeout, Failed };

/// One overlapped read or write, bounded by `deadline`.
fn transfer(pipe: win.HANDLE, event: win.HANDLE, comptime direction: enum { read, write }, buffer: []u8, deadline: u64) TransferError!win.DWORD {
    var overlapped: win.OVERLAPPED = .{ .hEvent = event };
    const length: win.DWORD = @intCast(buffer.len);
    const started = switch (direction) {
        .read => win.ReadFile(pipe, buffer.ptr, length, null, &overlapped),
        .write => win.WriteFile(pipe, buffer.ptr, length, null, &overlapped),
    };
    if (started == 0 and lastError() != win.ERROR_IO_PENDING) return error.Failed;
    const waited = win.WaitForSingleObject(event, waitMs(remainingMs(deadline) orelse 0));
    if (waited != win.WAIT_OBJECT_0) {
        _ = win.CancelIo(pipe);
        var ignored: win.DWORD = 0;
        _ = win.GetOverlappedResult(pipe, &overlapped, &ignored, 1);
        return if (waited == win.WAIT_TIMEOUT) error.Timeout else error.Failed;
    }
    var transferred: win.DWORD = 0;
    if (win.GetOverlappedResult(pipe, &overlapped, &transferred, 0) == 0) return error.Failed;
    return transferred;
}

/// A finite Win32 wait: never 0 for WaitNamedPipe's "default" or
/// INFINITE's all-ones.
fn waitMs(remaining: u64) win.DWORD {
    return @intCast(std.math.clamp(remaining, 1, std.math.maxInt(win.DWORD) - 1));
}

/// Pipe names are machine-wide, so every name carries the login session
/// and a hash that includes the user SID, keeping each user's sessions
/// apart. The two scopes have disjoint name shapes: after
/// `native-sdk-instance-` an app name continues with the session's digits
/// and a root name with `root-`.
const pipe_name_capacity = 96;

fn endpointName(buffer: *[pipe_name_capacity:0]u16, session: u32, sid_text: []const u16, scope: Scope) [:0]const u16 {
    return switch (scope) {
        .app => |bundle_id| pipeName(buffer, session, sid_text, bundle_id),
        .root => rootPipeName(buffer, session, sid_text, scope),
    };
}

/// `\\.\pipe\native-sdk-instance-<session>-<hash>`, the hash a Wyhash of
/// the bundle id and user SID: the name every version has used for the
/// default data directory. It must not change, or an installed older
/// version and a newer one would both own the app during an upgrade.
fn pipeName(buffer: *[pipe_name_capacity:0]u16, session: u32, sid_text: []const u16, bundle_id: []const u8) [:0]const u16 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(bundle_id);
    hasher.update("\x00");
    hasher.update(std.mem.sliceAsBytes(sid_text));
    var ascii: [pipe_name_capacity]u8 = undefined;
    const text = std.fmt.bufPrint(&ascii, "\\\\.\\pipe\\native-sdk-instance-{d}-{x:0>16}", .{ session, hasher.final() }) catch unreachable;
    return widenName(buffer, text);
}

/// `\\.\pipe\native-sdk-instance-root-<session>-<digest>`, the digest
/// `Scope.digest` of the root for the user SID, in lowercase hex.
fn rootPipeName(buffer: *[pipe_name_capacity:0]u16, session: u32, sid_text: []const u16, scope: Scope) [:0]const u16 {
    const hex = std.fmt.bytesToHex(scope.digest(std.mem.sliceAsBytes(sid_text)), .lower);
    var ascii: [pipe_name_capacity]u8 = undefined;
    const text = std.fmt.bufPrint(&ascii, "\\\\.\\pipe\\native-sdk-instance-root-{d}-{s}", .{ session, &hex }) catch unreachable;
    return widenName(buffer, text);
}

fn widenName(buffer: *[pipe_name_capacity:0]u16, text: []const u8) [:0]const u16 {
    for (text, 0..) |byte, index| buffer[index] = byte;
    buffer[text.len] = 0;
    return buffer[0..text.len :0];
}

/// The current user's SID (as SDDL text) and login session.
const Identity = struct {
    session: u32,
    sid_text: [sid_text_capacity]u16,
    sid_text_len: usize,

    const sid_text_capacity = 192;

    fn loadCurrent(self: *Identity) bool {
        if (comptime !is_windows) return false;
        if (win.ProcessIdToSessionId(win.GetCurrentProcessId(), &self.session) == 0) return false;
        var token_buffer: [token_user_capacity]u8 align(@alignOf(usize)) = undefined;
        const sid = tokenUserSid(win.GetCurrentProcess(), &token_buffer) orelse return false;
        var text: ?[*:0]u16 = null;
        if (win.ConvertSidToStringSidW(sid, &text) == 0) return false;
        const owned_text = text orelse return false;
        defer _ = win.LocalFree(@ptrCast(owned_text));
        const span = std.mem.span(owned_text);
        if (span.len > self.sid_text.len) return false;
        @memcpy(self.sid_text[0..span.len], span);
        self.sid_text_len = span.len;
        return true;
    }

    fn sidText(self: *const Identity) []const u16 {
        return self.sid_text[0..self.sid_text_len];
    }
};

/// The endpoint's descriptor: owned by the current user (an elevated
/// token would otherwise make Administrators the owner, which the owner
/// check below would refuse), a protected DACL granting that user alone,
/// and a medium mandatory label so a non-elevated later launch can reach
/// an elevated owner.
const Security = struct {
    descriptor: ?*anyopaque = null,
    attributes: win.SECURITY_ATTRIBUTES = undefined,

    fn init(self: *Security, sid_text: []const u16) bool {
        if (comptime !is_windows) return false;
        const owner_part = std.unicode.utf8ToUtf16LeStringLiteral("O:");
        const dacl_part = std.unicode.utf8ToUtf16LeStringLiteral("D:P(A;;GA;;;");
        const label_part = std.unicode.utf8ToUtf16LeStringLiteral(")S:(ML;;NW;;;ME)");
        var sddl: [owner_part.len + dacl_part.len + label_part.len + 2 * Identity.sid_text_capacity:0]u16 = undefined;
        var len: usize = 0;
        for ([_][]const u16{ owner_part, sid_text, dacl_part, sid_text, label_part }) |part| {
            @memcpy(sddl[len..][0..part.len], part);
            len += part.len;
        }
        sddl[len] = 0;
        self.descriptor = null;
        if (win.ConvertStringSecurityDescriptorToSecurityDescriptorW(&sddl, win.SDDL_REVISION_1, &self.descriptor, null) == 0) return false;
        self.attributes = .{
            .nLength = @sizeOf(win.SECURITY_ATTRIBUTES),
            .lpSecurityDescriptor = self.descriptor,
            .bInheritHandle = .FALSE,
        };
        return true;
    }

    fn deinit(self: *Security) void {
        if (self.descriptor) |descriptor| _ = win.LocalFree(descriptor);
        self.descriptor = null;
    }
};

const token_user_capacity = 256;

/// The token user's SID, pointing into `buffer`.
fn tokenUserSid(process: win.HANDLE, buffer: *align(@alignOf(usize)) [token_user_capacity]u8) ?*anyopaque {
    var token: win.HANDLE = undefined;
    if (win.OpenProcessToken(process, win.TOKEN_QUERY, &token) == 0) return null;
    defer _ = win.CloseHandle(token);
    var needed: win.DWORD = 0;
    if (win.GetTokenInformation(token, win.TokenUser, buffer, buffer.len, &needed) == 0) return null;
    const user: *const win.TOKEN_USER = @ptrCast(buffer);
    return user.User.Sid;
}

/// Whether a connected endpoint belongs to this user in this login
/// session. Reads only the pipe handle: querying the owner's process
/// would need PROCESS_QUERY_INFORMATION, which a non-elevated launch
/// never holds on an elevated owner.
fn trustedEndpoint(pipe: win.HANDLE) bool {
    var own_session: win.DWORD = 0;
    var server_session: win.DWORD = 0;
    if (win.ProcessIdToSessionId(win.GetCurrentProcessId(), &own_session) == 0) return false;
    if (win.GetNamedPipeServerSessionId(pipe, &server_session) == 0) return false;
    if (own_session != server_session) return false;
    var endpoint_owner: ?*anyopaque = null;
    var descriptor: ?*anyopaque = null;
    if (win.GetSecurityInfo(pipe, win.SE_FILE_OBJECT, win.OWNER_SECURITY_INFORMATION, &endpoint_owner, null, null, null, &descriptor) != 0) return false;
    defer _ = win.LocalFree(descriptor);
    var own_buffer: [token_user_capacity]u8 align(@alignOf(usize)) = undefined;
    const own = tokenUserSid(win.GetCurrentProcess(), &own_buffer) orelse return false;
    const found = endpoint_owner orelse return false;
    return win.EqualSid(own, found) != 0;
}

fn lastError() u32 {
    return @intFromEnum(std.os.windows.GetLastError());
}

/// Self-contained Win32 surface, declared here like `pty_windows.zig`
/// does so the runtime keeps no dependence on the platform layer.
const win = struct {
    const HANDLE = std.os.windows.HANDLE;
    const DWORD = u32;
    const BOOL = i32;
    const SECURITY_ATTRIBUTES = std.os.windows.SECURITY_ATTRIBUTES;
    const OVERLAPPED = extern struct {
        Internal: usize = 0,
        InternalHigh: usize = 0,
        Offset: DWORD = 0,
        OffsetHigh: DWORD = 0,
        hEvent: ?HANDLE = null,
    };
    const SID_AND_ATTRIBUTES = extern struct {
        Sid: *anyopaque,
        Attributes: DWORD,
    };
    const TOKEN_USER = extern struct {
        User: SID_AND_ATTRIBUTES,
    };

    const INVALID_HANDLE_VALUE = std.os.windows.INVALID_HANDLE_VALUE;
    const GENERIC_READ: DWORD = 0x8000_0000;
    const GENERIC_WRITE: DWORD = 0x4000_0000;
    const OPEN_EXISTING: DWORD = 3;
    const PIPE_ACCESS_DUPLEX: DWORD = 0x3;
    const FILE_FLAG_FIRST_PIPE_INSTANCE: DWORD = 0x0008_0000;
    const FILE_FLAG_OVERLAPPED: DWORD = 0x4000_0000;
    const PIPE_TYPE_MESSAGE: DWORD = 0x4;
    const PIPE_READMODE_MESSAGE: DWORD = 0x2;
    const PIPE_WAIT: DWORD = 0x0;
    const PIPE_REJECT_REMOTE_CLIENTS: DWORD = 0x8;
    const TOKEN_QUERY: DWORD = 0x0008;
    const TokenUser: u32 = 1;
    const SDDL_REVISION_1: DWORD = 1;
    const SE_FILE_OBJECT: u32 = 1;
    const OWNER_SECURITY_INFORMATION: DWORD = 0x1;
    const WAIT_OBJECT_0: DWORD = 0;
    const WAIT_TIMEOUT: DWORD = 0x102;
    const ERROR_FILE_NOT_FOUND: u32 = 2;
    const ERROR_ACCESS_DENIED: u32 = 5;
    const ERROR_PIPE_BUSY: u32 = 231;
    const ERROR_NO_DATA: u32 = 232;
    const ERROR_MORE_DATA: u32 = 234;
    const ERROR_PIPE_CONNECTED: u32 = 535;
    const ERROR_IO_PENDING: u32 = 997;

    extern "kernel32" fn GetModuleFileNameW(module: ?HANDLE, path: [*]u16, size: DWORD) callconv(.winapi) DWORD;
    extern "kernel32" fn CreateNamedPipeW(
        lpName: [*:0]const u16,
        dwOpenMode: DWORD,
        dwPipeMode: DWORD,
        nMaxInstances: DWORD,
        nOutBufferSize: DWORD,
        nInBufferSize: DWORD,
        nDefaultTimeOut: DWORD,
        lpSecurityAttributes: ?*SECURITY_ATTRIBUTES,
    ) callconv(.winapi) HANDLE;
    extern "kernel32" fn ConnectNamedPipe(hNamedPipe: HANDLE, lpOverlapped: ?*OVERLAPPED) callconv(.winapi) BOOL;
    extern "kernel32" fn DisconnectNamedPipe(hNamedPipe: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn WaitNamedPipeW(lpNamedPipeName: [*:0]const u16, nTimeOut: DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn SetNamedPipeHandleState(hNamedPipe: HANDLE, lpMode: ?*DWORD, lpMaxCollectionCount: ?*DWORD, lpCollectDataTimeout: ?*DWORD) callconv(.winapi) BOOL;
    const SYNCHRONIZE: DWORD = 0x00100000;
    extern "kernel32" fn OpenProcess(access: DWORD, inherit: BOOL, pid: DWORD) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn GetNamedPipeServerProcessId(Pipe: HANDLE, ServerProcessId: *DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn GetNamedPipeServerSessionId(Pipe: HANDLE, ServerSessionId: *DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn CreateFileW(
        lpFileName: [*:0]const u16,
        dwDesiredAccess: DWORD,
        dwShareMode: DWORD,
        lpSecurityAttributes: ?*SECURITY_ATTRIBUTES,
        dwCreationDisposition: DWORD,
        dwFlagsAndAttributes: DWORD,
        hTemplateFile: ?HANDLE,
    ) callconv(.winapi) HANDLE;
    extern "kernel32" fn ReadFile(hFile: HANDLE, lpBuffer: [*]u8, nNumberOfBytesToRead: DWORD, lpNumberOfBytesRead: ?*DWORD, lpOverlapped: ?*OVERLAPPED) callconv(.winapi) BOOL;
    extern "kernel32" fn WriteFile(hFile: HANDLE, lpBuffer: [*]const u8, nNumberOfBytesToWrite: DWORD, lpNumberOfBytesWritten: ?*DWORD, lpOverlapped: ?*OVERLAPPED) callconv(.winapi) BOOL;
    extern "kernel32" fn FlushFileBuffers(hFile: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn CancelIo(hFile: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn GetOverlappedResult(hFile: HANDLE, lpOverlapped: *OVERLAPPED, lpNumberOfBytesTransferred: *DWORD, bWait: BOOL) callconv(.winapi) BOOL;
    extern "kernel32" fn CreateEventW(lpEventAttributes: ?*SECURITY_ATTRIBUTES, bManualReset: BOOL, bInitialState: BOOL, lpName: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn WaitForSingleObject(hHandle: HANDLE, dwMilliseconds: DWORD) callconv(.winapi) DWORD;
    extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn Sleep(dwMilliseconds: DWORD) callconv(.winapi) void;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) DWORD;
    extern "kernel32" fn ProcessIdToSessionId(dwProcessId: DWORD, pSessionId: *DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn LocalFree(hMem: ?*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "advapi32" fn OpenProcessToken(ProcessHandle: HANDLE, DesiredAccess: DWORD, TokenHandle: *HANDLE) callconv(.winapi) BOOL;
    extern "advapi32" fn GetTokenInformation(TokenHandle: HANDLE, TokenInformationClass: u32, TokenInformation: ?*anyopaque, TokenInformationLength: DWORD, ReturnLength: *DWORD) callconv(.winapi) BOOL;
    extern "advapi32" fn ConvertSidToStringSidW(Sid: *anyopaque, StringSid: *?[*:0]u16) callconv(.winapi) BOOL;
    extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorW(StringSecurityDescriptor: [*:0]const u16, StringSDRevision: DWORD, SecurityDescriptor: *?*anyopaque, SecurityDescriptorSize: ?*u32) callconv(.winapi) BOOL;
    extern "advapi32" fn EqualSid(pSid1: *anyopaque, pSid2: *anyopaque) callconv(.winapi) BOOL;
    extern "advapi32" fn GetSecurityInfo(
        handle: HANDLE,
        ObjectType: u32,
        SecurityInfo: DWORD,
        ppsidOwner: ?*?*anyopaque,
        ppsidGroup: ?*?*anyopaque,
        ppDacl: ?*?*anyopaque,
        ppSacl: ?*?*anyopaque,
        ppSecurityDescriptor: ?*?*anyopaque,
    ) callconv(.winapi) DWORD;
    extern "user32" fn AllowSetForegroundWindow(dwProcessId: DWORD) callconv(.winapi) BOOL;
};

const testing = std.testing;

test "a launch is the working directory then each argument, NUL-separated" {
    var buffer: [64]u8 = undefined;
    var writer: LaunchWriter = .init(&buffer, "C:\\work");
    writer.addArgument("--open");
    writer.addArgument("");
    try testing.expectEqualStrings("C:\\work\x00--open\x00", writer.bytes().?);

    var bare_buffer: [16]u8 = undefined;
    const bare: LaunchWriter = .init(&bare_buffer, "/tmp");
    try testing.expectEqualStrings("/tmp", bare.bytes().?);
}

test "a launch that does not fit encodes to nothing" {
    var buffer: [8]u8 = undefined;
    var writer: LaunchWriter = .init(&buffer, "C:\\work");
    writer.addArgument("x");
    try testing.expect(writer.bytes() == null);
    writer.addArgument("");
    try testing.expect(writer.bytes() == null);
}

test "a launcher inside its AppImage mount reports the AppImage file" {
    const image = "/home/u/Apps/Demo.AppImage";
    const inside = "/tmp/.mount_abc/usr/bin/demo";
    try testing.expectEqualStrings(image, launcherPath(inside, image, "/tmp/.mount_abc"));
    try testing.expectEqualStrings(image, launcherPath(inside, image, "/tmp/.mount_abc/"));
    try testing.expectEqualStrings(image, launcherPath(inside, image, "/tmp/.mount_abc//"));
}

test "a launcher outside APPDIR, or without a complete AppImage environment, reports itself" {
    const image = "/home/u/Apps/Demo.AppImage";
    const inside = "/tmp/.mount_abc/usr/bin/demo";
    // Inherited from an AppImage that started this process.
    try testing.expectEqualStrings("/usr/bin/demo", launcherPath("/usr/bin/demo", image, "/tmp/.mount_abc"));
    // A lookalike mount name is not a directory boundary.
    try testing.expectEqualStrings(inside, launcherPath(inside, image, "/tmp/.mount_ab"));
    try testing.expectEqualStrings(inside, launcherPath(inside, image, "/tmp/.mount_abc/usr/bin/demo"));
    // Missing, empty or relative variables.
    try testing.expectEqualStrings(inside, launcherPath(inside, null, "/tmp/.mount_abc"));
    try testing.expectEqualStrings(inside, launcherPath(inside, image, null));
    try testing.expectEqualStrings(inside, launcherPath(inside, null, null));
    try testing.expectEqualStrings(inside, launcherPath(inside, "", "/tmp/.mount_abc"));
    try testing.expectEqualStrings(inside, launcherPath(inside, "Demo.AppImage", "/tmp/.mount_abc"));
    try testing.expectEqualStrings(inside, launcherPath(inside, image, "tmp/.mount_abc"));
    try testing.expectEqualStrings(inside, launcherPath(inside, image, ""));
    // The root holds every path, so it names no mount.
    try testing.expectEqualStrings(inside, launcherPath(inside, image, "/"));
    try testing.expectEqualStrings(inside, launcherPath(inside, image, "//"));
}

test "every notification result has its own exit code and only delivery exits zero" {
    const results = std.enums.values(NotifyResult);
    for (results, 0..) |result, index| {
        try testing.expectEqual(result == .delivered, result.exitCode() == 0);
        for (results[index + 1 ..]) |other| try testing.expect(result.exitCode() != other.exitCode());
    }
}

test "only the first claim in a process claims; later calls are no-ops" {
    owner.lock();
    const saved = owner.claim_started;
    owner.claim_started = false;
    owner.unlock();
    defer {
        owner.lock();
        owner.claim_started = saved;
        owner.unlock();
    }
    try testing.expect(beginClaim());
    // A later claim answers null before touching its arguments, so a
    // standalone fallback is never retried mid-startup.
    try testing.expect(claim(testing.io, testing.allocator, undefined, .{ .app = "test.native_sdk.single_instance" }) == null);
    try testing.expect(!owned());
}

test "the source rejects unknown arguments" {
    try testing.expectError(error.InvalidChannelSourceArguments, attach("x", .{}));
}

test "only macOS accepts system opens without instance ownership" {
    if (builtin.os.tag == .macos) {
        try attach("", .{});
        defer forgetHandle(.{});
        try testing.expect(currentHandle() != null);
        return;
    }
    const expected = if (is_windows or is_posix_desktop) error.SingleInstanceNotOwned else error.UnsupportedChannelSource;
    try testing.expectError(expected, attach("", .{}));
}

test "a launch held with no live channel reports the core is not listening" {
    owner.lock();
    owner.handle = .{};
    owner.unlock();
    try testing.expectEqual(Reply.not_listening, deliverToCore(testing.io, .{ .base = "C:\\work" }, 0, null).?.code);
    // The dead handle answered `.closed` and was forgotten.
    try testing.expect(currentHandle() == null);
    try testing.expectEqual(Reply.too_large, deliverToCore(testing.io, .{ .base = &([_]u8{'a'} ** (max_launch_bytes + 1)) }, 0, null).?.code);
}

test "system opens split at whole fields, with one empty cwd per record" {
    const Msg = union(enum) { event: effects.EffectChannelEvent };
    const Fx = effects.Effects(Msg);
    var fx = Fx.init(testing.allocator);
    defer fx.deinit();
    fx.executor = .fake;
    const handle = fx.openChannel(.{ .key = 1, .on_event = Fx.channelMsg(.event), .max_pending = 2 });
    owner.lock();
    owner.handle = handle;
    owner.unlock();
    defer forgetHandle(handle);

    const deadline = clock.monotonicMs() + hold_ms;
    const exact = "\x00" ++ ("x" ** (legacy_limit - 1));
    const oversized = exact ++ "y";
    const pair = "\x00/tmp/a b\x00probe://hello?x=two%20words";
    const drops = postOpenFields(testing.io, oversized ++ exact ++ pair ++ oversized, deadline);
    try testing.expectEqual(OpenDrops{ .too_large = 2 }, drops);

    // A full channel counts dropped records; the warning counts their items.
    try testing.expectEqual(OpenDrops{ .queue_full = 2 }, postOpenFields(testing.io, pair, deadline));
    const first = fx.takeMsg().?.event;
    try testing.expectEqualStrings(exact, first.bytes);
    try testing.expectEqual(@as(u32, 1), first.dropped_total);
    try testing.expectEqualStrings(pair, fx.takeMsg().?.event.bytes);
    try testing.expectEqual(OpenDrops{}, postOpenFields(testing.io, pair, deadline));
    try testing.expectEqualStrings(pair, fx.takeMsg().?.event.bytes);
}

test "system opens try the listener before checking the polling deadline" {
    const Fx = effects.Effects(union(enum) { event: effects.EffectChannelEvent });
    var fx = Fx.init(testing.allocator);
    defer fx.deinit();
    fx.executor = .fake;
    const handle = fx.openChannel(.{ .key = 1, .on_event = Fx.channelMsg(.event) });
    defer forgetHandle(handle);
    const pair = "\x00one\x00two";

    // Attach during the first polling sleep. No wall-clock sleep or thread
    // scheduling is needed to exercise the second pass through deliverToCore.
    const Listener = struct {
        handle: effects.ChannelHandle,
        attached_ms: ?u64 = null,

        fn attachDuringSleep(context: ?*anyopaque, _: std.Io.Timeout) std.Io.Cancelable!void {
            const listener: *@This() = @ptrCast(@alignCast(context.?));
            owner.lock();
            defer owner.unlock();
            owner.handle = listener.handle;
            listener.attached_ms = clock.monotonicMs();
        }
    };
    var listener: Listener = .{ .handle = handle };
    var vtable = testing.io.vtable.*;
    vtable.sleep = Listener.attachDuringSleep;
    const io: std.Io = .{ .vtable = &vtable, .userdata = &listener };
    const poll_deadline = clock.monotonicMs() + hold_ms;
    try testing.expectEqual(OpenDrops{}, postOpenFields(io, pair, poll_deadline));
    try testing.expect(listener.attached_ms.? < poll_deadline);
    try testing.expectEqualStrings(pair, fx.takeMsg().?.event.bytes);

    // On the first poll after the deadline, a live listener still wins.
    try testing.expectEqual(OpenDrops{}, postOpenFields(testing.io, pair, 0));
    try testing.expectEqualStrings(pair, fx.takeMsg().?.event.bytes);

    // No listener on that poll: count every item in the expired batch.
    forgetHandle(handle);
    const exact = "\x00" ++ ("x" ** (legacy_limit - 1));
    try testing.expectEqual(OpenDrops{ .not_listening = 3 }, postOpenFields(testing.io, exact ++ pair, 0));
    try testing.expect(fx.takeMsg() == null);
}

test "confirmation tokens expire on reply, timeout, and closing" {
    const Fx = effects.Effects(union(enum) { event: effects.EffectChannelEvent });
    var fx = Fx.init(testing.allocator);
    defer fx.deinit();
    fx.executor = .fake;
    const handle = fx.openChannel(.{ .key = 1, .on_event = Fx.channelMsg(.event) });
    const saved = owner;
    defer owner = saved;
    owner = .{ .owned = true, .confirm = true, .handle = handle };
    const token = "0123456789abcdef";
    try testing.expectEqualStrings("unknown_token", launchReply(token, true, "").?);
    try testing.expectEqualStrings("invalid_request", launchReply("ABCDEF0123456789", true, "").?);
    try testing.expectEqualStrings("invalid_request", launchReply(token, false, "x" ** 1025).?);
    try testing.expectEqualStrings("invalid_request", launchReply(token, false, "\xff").?);

    const deadline = clock.monotonicMs() + notify_timeout_ms;
    for ([_]bool{ true, false }) |accept| {
        try testing.expectEqual(Reply.accepted, postLaunch(testing.io, .{ .base = "/cwd\x00arg" }, deadline, null).?);
        const fields = fx.takeMsg().?.event.bytes;
        try testing.expectEqualStrings("\x00/cwd\x00arg", fields[16..]);
        const actual = fields[0..16].*;
        try testing.expect(launchReply(&actual, accept, "locked") == null);
        try testing.expectEqualStrings("unknown_token", launchReply(&actual, true, "").?);
        const reply = waitForReply(testing.io).?;
        try testing.expectEqual(if (accept) Reply.accepted else Reply.rejected, reply.code);
        try testing.expectEqualStrings(if (accept) "" else "locked", reply.reason[0..reply.reason_len]);
        try testing.expectEqualStrings("unknown_token", launchReply(&actual, true, "").?);
    }

    try testing.expectEqual(Reply.accepted, postLaunch(testing.io, .{ .base = "/cwd" }, 0, null).?);
    const expired = fx.takeMsg().?.event.bytes[0..16].*;
    try testing.expectEqualStrings("unknown_token", launchReply(&expired, true, "").?);
    try testing.expect(waitForReply(testing.io) == null);
    try testing.expect(owner.pending == null);

    try testing.expectEqual(Reply.accepted, postLaunch(testing.io, .{ .base = "/cwd" }, deadline, null).?);
    const closing_token = fx.takeMsg().?.event.bytes[0..16].*;
    beginClosing();
    try testing.expectEqualStrings("unknown_token", launchReply(&closing_token, false, "").?);
    try testing.expectEqual(Reply.closing, waitForReply(testing.io).?.code);
    try testing.expectEqual(Reply.closing, deliverToCore(testing.io, .{ .base = "/new" }, deadline, deadline).?.code);
    try testing.expectEqual(OpenDrops{ .closing = 1 }, postOpenFields(testing.io, "\x00/new", deadline));
    try testing.expect(fx.takeMsg() == null);
    owner.owned = false;
    try testing.expectEqualStrings("unsupported", launchReply(token, true, "").?);
}

test "IPC waits for a source that opens between five and ten seconds" {
    const Fx = effects.Effects(union(enum) { event: effects.EffectChannelEvent });
    var fx = Fx.init(testing.allocator);
    defer fx.deinit();
    const handle = fx.openChannel(.{ .key = 1, .on_event = Fx.channelMsg(.event) });
    const saved = owner;
    defer owner = saved;
    owner = .{ .owned = true };
    const Late = struct {
        fn open(channel: effects.ChannelHandle) void {
            std.Io.sleep(testing.io, .fromMilliseconds(5250), .awake) catch unreachable;
            attach("", channel) catch unreachable;
        }
    };
    const thread = try std.Thread.spawn(.{}, Late.open, .{handle});
    defer thread.join();
    var core: CoreSink = .{ .io = testing.io };
    defer core.finish();
    const response = core.sink().deliver(.{ .base = "/late", .activation_token = "before-wait" }, clock.monotonicMs() + notify_timeout_ms).?;
    const activation = takeActivationToken().?;
    defer activation.deinit();
    try testing.expect(clock.monotonicMs() - activation.received_ms >= hold_ms);
    try testing.expectEqual(Reply.accepted, response.code);
    try testing.expectEqualStrings("/late", fx.takeMsg().?.event.bytes);
}

test "queue retries deliver once and count only a final refusal" {
    const Fx = effects.Effects(union(enum) { event: effects.EffectChannelEvent });
    var fx = Fx.init(testing.allocator);
    defer fx.deinit();
    const handle = fx.openChannel(.{ .key = 1, .on_event = Fx.channelMsg(.event), .max_pending = 1 });
    const saved = owner;
    defer owner = saved;
    owner = .{ .handle = handle };
    try testing.expectEqual(effects.ChannelHandle.PostResult.accepted, handle.post("first"));
    const Consumer = struct {
        fx: *Fx,
        polls: usize = 0,
        flushed: ?effects.EffectChannelEvent = null,

        fn drain(context: ?*anyopaque, _: std.Io.Timeout) std.Io.Cancelable!void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.polls += 1;
            if (self.polls == 3) self.flushed = self.fx.takeMsg().?.event;
        }
    };
    var consumer: Consumer = .{ .fx = &fx };
    var vtable = testing.io.vtable.*;
    vtable.sleep = Consumer.drain;
    const io: std.Io = .{ .vtable = &vtable, .userdata = &consumer };
    const deadline = clock.monotonicMs() + notify_timeout_ms;
    try testing.expectEqual(Reply.accepted, deliverToCore(io, .{ .base = "/next" }, deadline, deadline).?.code);
    try testing.expectEqual(3, consumer.polls);
    try testing.expectEqual(0, consumer.flushed.?.dropped_pending);
    try testing.expectEqual(0, consumer.flushed.?.dropped_total);
    const next = fx.takeMsg().?.event;
    try testing.expectEqualStrings("/next", next.bytes);
    try testing.expectEqual(0, next.dropped_pending);
    try testing.expectEqual(0, next.dropped_total);
    try testing.expect(fx.takeMsg() == null);
    _ = handle.post("full");
    try testing.expectEqual(Reply.queue_full, deliverToCore(testing.io, .{ .base = "/expired" }, clock.monotonicMs() + 50, deadline).?.code);
    try testing.expectEqual(1, fx.takeMsg().?.event.dropped_total);
}

test "a 100 KiB launch preserves hundreds of arguments in every subscription" {
    const Fx = effects.Effects(union(enum) { event: effects.EffectChannelEvent });
    var fx = Fx.init(testing.allocator);
    defer fx.deinit();
    const handle = fx.openChannel(.{ .key = 1, .on_event = Fx.channelMsg(.event) });
    const saved = owner;
    defer owner = saved;
    owner = .{ .owned = true };
    const path = "/路径/" ++ ("a" ** 240);
    const base = "/cwd" ++ (("\x00" ++ path ++ "\x00") ** 400);
    const deadline = clock.monotonicMs() + notify_timeout_ms;
    for ([_][]const u8{ "confirm", "info", "confirm,info" }) |mode| {
        try attach(mode, handle);
        const launch: Launch = .{ .base = base, .info = .{ .version = "2", .executable_path = "/app" } };
        try testing.expectEqual(Reply.accepted, postLaunch(testing.io, launch, deadline, null).?);
        const record = fx.takeMsg().?.event.bytes;
        var parsed = try parseLaunch(record, owner.confirm);
        try testing.expectEqualStrings("/cwd", parsed.cwd);
        if (owner.info) try testing.expectEqualStrings("/app", parsed.info.?.executable_path);
        for (0..400) |_| {
            try testing.expectEqualStrings(path, parsed.arguments.next().?);
            try testing.expectEqualStrings("", parsed.arguments.next().?);
        }
        try testing.expect(parsed.arguments.next() == null);
        if (owner.confirm) {
            try testing.expect(launchReply(parsed.token, true, "") == null);
            try testing.expectEqual(Reply.accepted, waitForReply(testing.io).?.code);
        }
    }
    try attach("", handle);
    const exact = "x" ** (256 * 1024);
    try testing.expectEqual(Reply.accepted, postLaunch(testing.io, .{ .base = exact }, deadline, null).?);
    try testing.expectEqualStrings(exact, fx.takeMsg().?.event.bytes);
    try testing.expectEqual(Reply.too_large, postLaunch(testing.io, .{ .base = exact ++ "x" }, deadline, null).?);
    try testing.expectEqual(6, NotifyResult.too_large.exitCode());
}

test "the new frame keeps the client deadline across a busy listener and fits legacy endpoints" {
    var request: [nsl4_header_len + 1 + legacy_limit]u8 = undefined;
    var recorder: Recorder = .{ .answer = .accepted };
    const expired = encodeRequest(&request, .nsl2, .{ .base = "/expired" }, 0);
    try testing.expect(answer(expired, recorder.sink(), clock.monotonicMs() + notify_timeout_ms) == null);
    try testing.expectEqual(@as(usize, 0), recorder.launch_len);

    const deadline = clock.monotonicMs() + notify_timeout_ms;
    const launch = "/" ++ "x" ** (legacy_limit - 1);
    for ([_]usize{ 1, legacy_limit - deadline_header_len, legacy_limit }) |n| {
        for ([_]Protocol{ .nsl4, .nsl3, .nsl2, .nsl1 }) |protocol| {
            const frame = encodeRequest(&request, protocol, .{ .base = launch[0..n] }, deadline);
            try testing.expect(frame.len <= request_capacity);
            try testing.expectEqual(Reply.accepted, answer(frame, recorder.sink(), deadline).?.code);
            try testing.expectEqualStrings(launch[0..n], recorder.launch[0..recorder.launch_len]);
        }
    }
}

test "explicit magic rejection downgrades once per generation before delivery" {
    const base = "/here\x00two words\x00";
    const launch: Launch = .{ .base = base, .info = .{ .version = "1.2.3+build", .executable_path = "/new/app" } };
    const deadline = clock.monotonicMs() + notify_timeout_ms;
    for ([_]Protocol{ .nsl4, .nsl3, .nsl2, .nsl1 }) |supported| {
        var recorder: Recorder = .{ .answer = .accepted };
        var attempt: Handoff = .{};
        var requests: usize = 0;
        while (requests < 4) {
            requests += 1;
            var out: [4 + legacy_limit]u8 = undefined;
            const frame = encodeRequest(&out, attempt.protocol, launch, deadline);
            const reply: Response = if (@intFromEnum(attempt.protocol) < @intFromEnum(supported))
                .{ .code = .bad_request }
            else
                answer(frame, recorder.sink(), deadline).?;
            var response: [reply_capacity]u8 = undefined;
            if (attempt.observe(decodeResponse(reply.encode(&response)))) |result| {
                try testing.expectEqual(NotifyResult.delivered, result);
                break;
            }
            try testing.expectEqual(@as(usize, 0), recorder.launch_len);
        }
        try testing.expectEqual(supported, attempt.protocol);
        try testing.expectEqual(@as(usize, switch (supported) {
            .probe4 => unreachable,
            .nsl4 => 1,
            .nsl3 => 2,
            .nsl2 => 3,
            .nsl1 => 4,
        }), requests);
        const expected = if (supported == .nsl3 or supported == .nsl4) "\xfe1.2.3+build\x00/new/app\x00" ++ base else base;
        try testing.expectEqualStrings(expected, recorder.launch[0..recorder.launch_len]);
        try testing.expectEqual(NotifyResult.ipc_failed, attempt.observe(decodeResponse("")).?);
    }
}

test "subscribed source chooses launcher info and confirmation independently" {
    if (comptime !is_windows and !is_posix_desktop) return error.SkipZigTest;
    const Fx = effects.Effects(union(enum) { event: effects.EffectChannelEvent });
    var fx = Fx.init(testing.allocator);
    defer fx.deinit();
    fx.executor = .fake;
    const handle = fx.openChannel(.{ .key = 1, .on_event = Fx.channelMsg(.event) });
    const saved = owner;
    defer owner = saved;
    owner = .{ .owned = true };
    const deadline = clock.monotonicMs() + notify_timeout_ms;
    const base = "/here\x00a\x00";
    const info: LauncherInfo = .{ .version = "2.0.0", .executable_path = "/app" };
    for ([_][]const u8{ "", "info", "confirm", "confirm,info" }) |option| {
        try attach(option, handle);
        const confirm = std.mem.startsWith(u8, option, "confirm");
        const want_info = std.mem.endsWith(u8, option, "info");
        for ([_]?LauncherInfo{ info, null }) |sender_info| {
            const launch: Launch = .{ .base = base, .info = sender_info };
            try testing.expectEqual(Reply.accepted, postLaunch(testing.io, launch, deadline, null).?);
            const bytes = fx.takeMsg().?.event.bytes;
            var parsed = try parseLaunch(bytes, confirm);
            try testing.expectEqualDeep(if (want_info) sender_info else null, parsed.info);
            try testing.expectEqualStrings("/here", parsed.cwd);
            try testing.expectEqualStrings("a", parsed.arguments.next().?);
            try testing.expectEqualStrings("", parsed.arguments.next().?);
            try testing.expect(parsed.arguments.next() == null);
            try testing.expectEqual(@as(usize, if (confirm) 16 else 0), parsed.token.len);
            if (parsed.info == null) try testing.expectEqualStrings(base, bytes[if (confirm) @as(usize, 17) else 0..]);
            if (confirm) {
                try testing.expect(launchReply(parsed.token, true, "") == null);
                try testing.expectEqual(Reply.accepted, waitForReply(testing.io).?.code);
            }
        }
    }
}

test "oversized launcher info yields the complete base at the wire and confirm limits" {
    var request: [4 + legacy_limit + deadline_header_len]u8 = undefined;
    var recorder: Recorder = .{ .answer = .accepted };
    const deadline = clock.monotonicMs() + notify_timeout_ms;
    const info: LauncherInfo = .{ .version = "1", .executable_path = "/bin/app" };
    const base = "/" ++ ("x" ** (legacy_limit - 1));
    for ([_]usize{ legacy_limit, legacy_limit - 17 }) |len| {
        const launch: Launch = .{ .base = base[0..len], .info = info };
        const frame = encodeRequest(&request, .nsl3, launch, deadline);
        try testing.expectEqual(Reply.accepted, answer(frame, recorder.sink(), deadline).?.code);
        try testing.expectEqualStrings(launch.base, recorder.launch[0..recorder.launch_len]);
    }
    // Fits the frame with its 9-byte deadline but not a 17-byte token.
    const launch: Launch = .{ .base = base[0 .. legacy_limit - 22], .info = info };
    var out: [legacy_limit]u8 = undefined;
    try testing.expect((try Launch.decode(launch.write(out[9..], true))).info != null);
    try testing.expectEqualStrings(launch.base, launch.write(out[17..], true));
    try testing.expectEqual(Reply.bad_request, answer("NSL3\xfe1\x00/unterminated", recorder.sink(), deadline).?.code);
}

test "legacy clients receive one byte even for closing and application rejections" {
    var recorder: Recorder = .{ .answer = .accepted };
    var buffer: [reply_capacity]u8 = undefined;
    for ([_]Reply{ .accepted, .closing, .rejected }) |code| {
        recorder.answer = code;
        const old = answer(legacy_magic ++ "/cwd", recorder.sink(), 0).?;
        const new = answer(request_magic ++ "/cwd", recorder.sink(), 0).?;
        const legacy_code: Reply = if (code == .accepted) .accepted else .not_listening;
        try testing.expectEqualSlices(u8, &.{@intFromEnum(legacy_code)}, old.encode(&buffer));
        try testing.expectEqual(code, new.code);
        if (code == .rejected) try testing.expectEqualStrings("locked", new.encode(&buffer)[1..]);
    }
}

test "the endpoint name separates bundle ids, users, and sessions" {
    const sid_a = std.unicode.utf8ToUtf16LeStringLiteral("S-1-5-21-1-1001");
    const sid_b = std.unicode.utf8ToUtf16LeStringLiteral("S-1-5-21-1-1002");
    var first: [pipe_name_capacity:0]u16 = undefined;
    var second: [pipe_name_capacity:0]u16 = undefined;
    const base = pipeName(&first, 1, sid_a, "dev.example.app");
    try testing.expect(std.mem.startsWith(u16, base, std.unicode.utf8ToUtf16LeStringLiteral("\\\\.\\pipe\\native-sdk-instance-1-")));
    try testing.expectEqualSlices(u16, base, pipeName(&second, 1, sid_a, "dev.example.app"));
    try testing.expect(!std.mem.eql(u16, base, pipeName(&second, 1, sid_a, "dev.example.other")));
    try testing.expect(!std.mem.eql(u16, base, pipeName(&second, 1, sid_b, "dev.example.app")));
    try testing.expect(!std.mem.eql(u16, base, pipeName(&second, 2, sid_a, "dev.example.app")));
}

/// The pipe name as ASCII, for comparing against literals.
fn narrowName(buffer: []u8, name: []const u16) []const u8 {
    for (name, 0..) |unit, index| buffer[index] = @intCast(unit);
    return buffer[0..name.len];
}

test "the default data directory keeps the endpoint name of earlier versions" {
    // Printed by main 41fa5a00's pipeName for these inputs, before data
    // directories keyed ownership. An installed older version and a
    // newer one find each other only while these stay byte-identical.
    const cases = [_]struct { u32, []const u16, []const u8, []const u8 }{
        .{ 1, std.unicode.utf8ToUtf16LeStringLiteral("S-1-5-21-1-1001"), "dev.example.app", "\\\\.\\pipe\\native-sdk-instance-1-0dbe9aa8a3a3f39b" },
        .{ 2, std.unicode.utf8ToUtf16LeStringLiteral("S-1-5-21-3623811015-3361044348-30300820-1013"), "dev.native_sdk.single_instance_probe", "\\\\.\\pipe\\native-sdk-instance-2-57fb7101749262e5" },
    };
    for (cases) |case| {
        var name_buffer: [pipe_name_capacity:0]u16 = undefined;
        var ascii: [pipe_name_capacity]u8 = undefined;
        const name = endpointName(&name_buffer, case[0], case[1], .{ .app = case[2] });
        try testing.expectEqualStrings(case[3], narrowName(&ascii, name));
        // Exactly the name a default launch claims.
        const default_data: app_data.AppData = .{};
        var claimed_buffer: [pipe_name_capacity:0]u16 = undefined;
        try testing.expectEqualSlices(u16, name, endpointName(&claimed_buffer, case[0], case[1], .of(case[2], &default_data)));
    }
}

test "an overridden data directory's endpoint is keyed by its root, user, and session" {
    const sid_a = std.unicode.utf8ToUtf16LeStringLiteral("S-1-5-21-1-1001");
    const sid_b = std.unicode.utf8ToUtf16LeStringLiteral("S-1-5-21-1-1002");
    var first: [pipe_name_capacity:0]u16 = undefined;
    var second: [pipe_name_capacity:0]u16 = undefined;
    const one: Scope = .{ .root = "C:\\Profiles\\One" };
    const base = endpointName(&first, 1, sid_a, one);
    var ascii: [pipe_name_capacity]u8 = undefined;
    const text = narrowName(&ascii, base);
    try testing.expect(std.mem.startsWith(u8, text, "\\\\.\\pipe\\native-sdk-instance-root-1-"));
    try testing.expectEqual("\\\\.\\pipe\\native-sdk-instance-root-1-".len + 2 * Scope.digest_len, text.len);
    for (text["\\\\.\\pipe\\native-sdk-instance-root-1-".len..]) |ch| try testing.expect(std.ascii.isDigit(ch) or (ch >= 'a' and ch <= 'f'));
    try testing.expectEqualSlices(u16, base, endpointName(&second, 1, sid_a, one));
    try testing.expect(!std.mem.eql(u16, base, endpointName(&second, 1, sid_a, .{ .root = "C:\\Profiles\\Two" })));
    try testing.expect(!std.mem.eql(u16, base, endpointName(&second, 1, sid_b, one)));
    try testing.expect(!std.mem.eql(u16, base, endpointName(&second, 2, sid_a, one)));
    // The longest root and session still fit the name buffer.
    const longest = [_]u8{'x'} ** app_data.max_root_bytes;
    _ = endpointName(&second, std.math.maxInt(u32), sid_a, .{ .root = &longest });
}

test "a default endpoint and an override endpoint never share a name" {
    const sid = std.unicode.utf8ToUtf16LeStringLiteral("S-1-5-21-1-1001");
    var app_buffer: [pipe_name_capacity:0]u16 = undefined;
    var root_buffer: [pipe_name_capacity:0]u16 = undefined;
    var app_ascii: [pipe_name_capacity]u8 = undefined;
    var root_ascii: [pipe_name_capacity]u8 = undefined;
    // Even the same string as a bundle id and as a root.
    for ([_][]const u8{ "dev.example.app", "C:\\Profiles\\One", "" }) |value| {
        const app_name = narrowName(&app_ascii, endpointName(&app_buffer, 7, sid, .{ .app = value }));
        const root_name = narrowName(&root_ascii, endpointName(&root_buffer, 7, sid, .{ .root = value }));
        try testing.expect(!std.mem.eql(u8, app_name, root_name));
        // Disjoint shapes: an app name continues with the session's
        // digits where a root name continues with `root-`.
        const prefix = "\\\\.\\pipe\\native-sdk-instance-";
        try testing.expect(std.ascii.isDigit(app_name[prefix.len]));
        try testing.expect(std.mem.startsWith(u8, root_name[prefix.len..], "root-"));
        // The shared digest separates the forms too, for hosts that key
        // both forms by it.
        const user = std.mem.sliceAsBytes(sid);
        try testing.expect(!std.mem.eql(u8, &(Scope{ .app = value }).digest(user), &(Scope{ .root = value }).digest(user)));
    }
}

test "a launch claims by the data directory it uses, not by whether it named one" {
    const default_data: app_data.AppData = .{};
    try testing.expectEqualDeep(Scope{ .app = "dev.example.app" }, Scope.of("dev.example.app", &default_data));
    const flagged: app_data.AppData = .{ .source = .flag, .root = "C:\\Profiles\\One" };
    try testing.expectEqualDeep(Scope{ .root = "C:\\Profiles\\One" }, Scope.of("dev.example.app", &flagged));
    const from_env: app_data.AppData = .{ .source = .env, .root = "/home/a/profile" };
    try testing.expectEqualDeep(Scope{ .root = "/home/a/profile" }, Scope.of("dev.example.app", &from_env));
    // A root whose data folder is the default data directory claims the
    // app, under the very name a launch without an override claims.
    const at_default: app_data.AppData = .{ .source = .flag, .root = "C:\\Users\\a\\AppData\\Local\\dev.example.app", .data_is_default = true };
    try testing.expectEqualDeep(Scope{ .app = "dev.example.app" }, Scope.of("dev.example.app", &at_default));
    const sid = std.unicode.utf8ToUtf16LeStringLiteral("S-1-5-21-1-1001");
    var name_buffer: [pipe_name_capacity:0]u16 = undefined;
    var ascii: [pipe_name_capacity]u8 = undefined;
    try testing.expectEqualStrings("\\\\.\\pipe\\native-sdk-instance-1-0dbe9aa8a3a3f39b", narrowName(&ascii, endpointName(&name_buffer, 1, sid, .of("dev.example.app", &at_default))));
}

test "every spelling of one data directory claims one endpoint" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const dirs = @import("app_dirs");
    const platform = dirs.currentPlatform();
    const identity: app_data.Identity = .{ .bundle_id = "dev.example.app", .app_name = "example" };
    const sep = std.fs.path.sep_str;
    var failure: app_data.Failure = .{};
    const spellings = [_][]const u8{
        "Profile Folder" ++ sep ++ "Root One",
        "Profile Folder/./Root One/../Root One/",
        // Case-insensitive file systems resolve to the on-disk case.
        if (is_windows or builtin.os.tag == .macos) "PROFILE FOLDER" ++ sep ++ "ROOT ONE" else "Profile Folder" ++ sep ++ "Root One",
    };
    const sid = std.unicode.utf8ToUtf16LeStringLiteral("S-1-5-21-1-1001");
    var expected: [pipe_name_capacity:0]u16 = undefined;
    const first_data = try app_data.resolveWith(allocator, testing.io, tmp.dir, platform, identity, .{ .source = .flag, .path = spellings[0] }, .{}, &failure);
    const first = endpointName(&expected, 1, sid, .of(identity.bundle_id, &first_data));
    for (spellings[1..]) |spelling| {
        const data = try app_data.resolveWith(allocator, testing.io, tmp.dir, platform, identity, .{ .source = .env, .path = spelling }, .{}, &failure);
        var name: [pipe_name_capacity:0]u16 = undefined;
        try testing.expectEqualSlices(u16, first, endpointName(&name, 1, sid, .of(identity.bundle_id, &data)));
    }
    const other_data = try app_data.resolveWith(allocator, testing.io, tmp.dir, platform, identity, .{ .source = .flag, .path = "Profile Folder" ++ sep ++ "Root Two" }, .{}, &failure);
    var other: [pipe_name_capacity:0]u16 = undefined;
    try testing.expect(!std.mem.eql(u16, first, endpointName(&other, 1, sid, .of(identity.bundle_id, &other_data))));
}

/// A per-test endpoint name, so concurrent test runs never collide.
fn testPipeName(buffer: *[pipe_name_capacity:0]u16, label: []const u8) [:0]const u16 {
    var bundle: [96]u8 = undefined;
    const id = std.fmt.bufPrint(&bundle, "test.native_sdk.single_instance.{s}.{d}", .{ label, win.GetCurrentProcessId() }) catch unreachable;
    return pipeName(buffer, 0, std.unicode.utf8ToUtf16LeStringLiteral("test"), id);
}

const Recorder = struct {
    answer: Reply,
    launch: [max_launch_bytes]u8 = undefined,
    launch_len: usize = 0,

    fn sink(self: *Recorder) Sink {
        return .{ .context = self, .deliver_fn = deliver };
    }

    fn deliver(context: *anyopaque, launch: Launch, _: u64) ?Response {
        const self: *Recorder = @ptrCast(@alignCast(context));
        self.launch_len = launch.write(&self.launch, true).len;
        var response: Response = .{ .code = self.answer };
        if (self.answer == .rejected) {
            response.reason[0..6].* = "locked".*;
            response.reason_len = 6;
        }
        return response;
    }
};

test "exactly one process owns a name, and ownership ends with the owner" {
    if (comptime !is_windows) return error.SkipZigTest;
    var name_buffer: [pipe_name_capacity:0]u16 = undefined;
    const name = testPipeName(&name_buffer, "ownership");
    var security: Security = undefined;
    try initTestSecurity(&security);
    defer security.deinit();
    const first = createEndpoint(name, &security.attributes);
    try testing.expect(first == .owned);
    try testing.expect(createEndpoint(name, &security.attributes) == .taken);
    _ = win.CloseHandle(first.owned);
    const next = createEndpoint(name, &security.attributes);
    try testing.expect(next == .owned);
    _ = win.CloseHandle(next.owned);
}

test "a later launch reaches the owner and carries the owner's answer back" {
    if (comptime !is_windows) return error.SkipZigTest;
    var name_buffer: [pipe_name_capacity:0]u16 = undefined;
    const name = testPipeName(&name_buffer, "delivery");
    var security: Security = undefined;
    try initTestSecurity(&security);
    defer security.deinit();
    const created = createEndpoint(name, &security.attributes);
    try testing.expect(created == .owned);
    defer _ = win.CloseHandle(created.owned);

    const answers = [_]struct { Reply, NotifyResult }{
        .{ .accepted, .delivered },
        .{ .not_listening, .not_listening },
        .{ .queue_full, .queue_full },
        .{ .rejected, .rejected },
        .{ .closing, .closing },
    };
    for (answers) |pair| {
        var recorder: Recorder = .{ .answer = pair[0] };
        const server = try std.Thread.spawn(.{}, serveNext, .{ created.owned, recorder.sink() });
        const outcome = notify(name, .{ .base = "C:\\work\x00--open\x00notes.txt" }, clock.monotonicMs() + 5_000, .nsl2, null);
        server.join();
        try testing.expectEqual(NotifyOutcome{ .result = pair[1] }, outcome);
        try testing.expectEqualStrings("C:\\work\x00--open\x00notes.txt", recorder.launch[0..recorder.launch_len]);
    }
}

test "Windows reads a large NSL4 launch across pipe message fragments" {
    if (comptime !is_windows) return error.SkipZigTest;
    var name_buffer: [pipe_name_capacity:0]u16 = undefined;
    const name = testPipeName(&name_buffer, "fragments");
    var security: Security = undefined;
    try initTestSecurity(&security);
    defer security.deinit();
    const endpoint = createEndpoint(name, &security.attributes);
    try testing.expect(endpoint == .owned);
    defer _ = win.CloseHandle(endpoint.owned);

    var recorder: Recorder = .{ .answer = .accepted };
    const launch: Launch = .{ .base = "/cwd\x00" ++ ("x" ** (100 * 1024)) };
    var handoff = Handoff{};
    for ([_]Protocol{ .probe4, .nsl4 }) |protocol| {
        try testing.expectEqual(protocol, handoff.wireProtocol(launch));
        const server = try std.Thread.spawn(.{}, serveNext, .{ endpoint.owned, recorder.sink() });
        const outcome = notify(name, launch, clock.monotonicMs() + notify_timeout_ms, protocol, null);
        server.join();
        if (protocol == .probe4) {
            try testing.expect(handoff.observe(outcome) == null);
            try testing.expectEqual(0, recorder.launch_len);
        } else {
            try testing.expectEqual(NotifyResult.delivered, handoff.observe(outcome).?);
            try testing.expectEqualStrings(launch.base, recorder.launch[0..recorder.launch_len]);
        }
    }
}

test "a launch with no owner finds no endpoint, and a silent owner times out" {
    if (comptime !is_windows) return error.SkipZigTest;
    var name_buffer: [pipe_name_capacity:0]u16 = undefined;
    const name = testPipeName(&name_buffer, "silent");
    try testing.expectEqual(NotifyOutcome.vanished, notify(name, .{ .base = "C:\\work" }, clock.monotonicMs() + 1_000, .nsl2, null));

    var security: Security = undefined;
    try initTestSecurity(&security);
    defer security.deinit();
    const created = createEndpoint(name, &security.attributes);
    try testing.expect(created == .owned);
    defer _ = win.CloseHandle(created.owned);
    try testing.expectEqual(NotifyOutcome{ .result = .not_responding }, notify(name, .{ .base = "C:\\work" }, clock.monotonicMs() + 200, .nsl2, null));
}

test "an endpoint with the launcher's descriptor passes the handle-only owner check" {
    if (comptime !is_windows) return error.SkipZigTest;
    var name_buffer: [pipe_name_capacity:0]u16 = undefined;
    const name = testPipeName(&name_buffer, "trust");
    var security: Security = undefined;
    try initTestSecurity(&security);
    defer security.deinit();
    const created = createEndpoint(name, &security.attributes);
    try testing.expect(created == .owned);
    defer _ = win.CloseHandle(created.owned);
    const client = win.CreateFileW(name, win.GENERIC_READ | win.GENERIC_WRITE, 0, null, win.OPEN_EXISTING, win.FILE_FLAG_OVERLAPPED, null);
    try testing.expect(client != win.INVALID_HANDLE_VALUE);
    defer _ = win.CloseHandle(client);
    try testing.expect(trustedEndpoint(client));
}

/// The launcher's own descriptor for the current user, so the endpoint
/// tests exercise the owner, DACL, and label production creates.
fn initTestSecurity(security: *Security) !void {
    var identity: Identity = undefined;
    try testing.expect(identity.loadCurrent());
    try testing.expect(security.init(identity.sidText()));
}

test "POSIX socket names fit sun_path and never embed the data root" {
    if (comptime !is_posix_desktop) return error.SkipZigTest;
    const scope: Scope = .{ .root = &([_]u8{'x'} ** app_data.max_root_bytes) };
    const uid = Posix.c.geteuid();
    const digest = scope.digest(std.mem.asBytes(&uid));
    const addr = try Posix.socketAddress("/tmp/", digest);
    const name = std.mem.sliceTo(&addr.path, 0);
    try testing.expect(std.mem.startsWith(u8, name, "/tmp/native-sdk-"));
    try testing.expectEqual("/tmp/native-sdk-.sock".len + 2 * Scope.digest_len, name.len);
    const room = addr.path.len - 1 - (name.len - "/tmp".len);
    var dir: [108]u8 = @splat('x');
    dir[0] = '/';
    const longest = try Posix.socketAddress(dir[0..room], digest);
    try testing.expectEqual(longest.path.len - 1, std.mem.sliceTo(&longest.path, 0).len);
    if (builtin.os.tag == .macos) {
        const short = try Posix.darwinSocketAddress(dir[0 .. room + 1], digest);
        const path = std.mem.sliceTo(&short.path, 0);
        const name_bytes = std.fs.path.basename(path);
        var decoded: Posix.Digest = undefined;
        try std.base64.url_safe_no_pad.Decoder.decode(&decoded, name_bytes);
        try testing.expectEqualSlices(u8, &digest, &decoded);
        try testing.expectError(error.NoSpaceLeft, Posix.darwinSocketAddress(dir[0 .. short.path.len - name_bytes.len - 1], digest));
    } else {
        try testing.expectError(error.NoSpaceLeft, Posix.socketAddress(dir[0 .. room + 1], digest));
    }
}

test "macOS prefers a legacy-verifiable address and still reads a published compact address" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const io = testing.io;
    const uid = Posix.c.geteuid();
    var buffer: [64]u8 = @splat('c');
    _ = try std.fmt.bufPrint(&buffer, "/tmp/nsl-{d}-{x}-", .{ Posix.c.getpid(), testing.random_seed });
    buffer[buffer.len - 1] = '/';
    const path = buffer[0 .. buffer.len - 1];
    try std.Io.Dir.cwd().createDir(io, path, .fromMode(0o700));
    defer std.Io.Dir.cwd().deleteTree(io, path) catch {};
    const lock = try Posix.openLock(io, .{ .root = path });
    defer lock.close(io);
    const digest = try Posix.lockDigest(lock, uid);
    try testing.expectError(error.NoSpaceLeft, Posix.socketAddress(path, digest));
    const addr = try Posix.darwinTempEndpoint(io, &buffer, digest, uid);
    const dir = std.fs.path.dirname(std.mem.sliceTo(&addr.path, 0)).?;
    const legacy = try Posix.socketAddress(dir, digest);
    try testing.expectEqualSlices(u8, &legacy.path, &addr.path);
    const compact = try Posix.darwinSocketAddress(path, digest);
    try lock.writePositionalAll(io, &compact.path, 0);
    const published = (try Posix.publishedEndpoint(io, lock, digest, uid)).?;
    try testing.expectEqualStrings(&compact.path, &published.path);
    try testing.expect(try Posix.publishedEndpoint(io, lock, @splat(0), uid) == null);
}

test "macOS binds and reconnects inside a private directory longer than sun_path" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const io = testing.io;
    const uid = Posix.c.geteuid();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const name = "long-container-" ** 8;
    try tmp.dir.createDir(io, name, .fromMode(0o700));
    var dir = try tmp.dir.openDir(io, name, .{});
    defer dir.close(io);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = buffer[0..try dir.realPath(io, &buffer)];
    const lock = try Posix.openLock(io, .{ .root = path });
    defer lock.close(io);
    const digest = try Posix.lockDigest(lock, uid);
    try testing.expectError(error.NoSpaceLeft, Posix.darwinSocketAddress(path, digest));
    const addr = try Posix.darwinTempEndpoint(io, path, digest, uid);
    try lock.writePositionalAll(io, &addr.path, 0);
    const listener = try Posix.listen(io, &addr);
    defer _ = Posix.c.close(listener);
    const basename = std.fs.path.basename(std.mem.sliceTo(&addr.path, 0));
    const stat = try dir.statFile(io, basename, .{ .follow_symlinks = false });
    try testing.expectEqual(.unix_domain_socket, stat.kind);
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);

    const published = (try Posix.publishedEndpoint(io, lock, digest, uid)).?;
    const peer = try Posix.newSocket(false);
    defer _ = Posix.c.close(peer);
    try testing.expectEqual(@as(c_int, 0), Posix.c.connect(peer, @ptrCast(&published), @sizeOf(Posix.Address)));
    try testing.expect(try Posix.publishedEndpoint(io, lock, @splat(0), uid) == null);
    try testing.expectError(error.UnsafeRuntimeDirectory, Posix.darwinTempEndpoint(io, path, digest, uid ^ 1));
    try dir.setPermissions(io, .fromMode(0o755));
    try testing.expectError(error.UnsafeRuntimeDirectory, Posix.darwinTempEndpoint(io, path, digest, uid));
    try testing.expect(try Posix.publishedEndpoint(io, lock, digest, uid) == null);
}

test "POSIX locks survive contention and release on close without unlinking" {
    if (comptime !is_posix_desktop) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &path);
    const scope: Scope = .{ .root = path[0..n] };
    const first = try Posix.openLock(testing.io, scope);
    var first_open = true;
    defer if (first_open) first.close(testing.io);
    try testing.expect(try first.tryLock(testing.io, .exclusive));
    try testing.expect(Posix.c.fcntl(first.handle, Posix.c.F.GETFD) & std.posix.FD_CLOEXEC != 0);
    const second = try Posix.openLock(testing.io, scope);
    defer second.close(testing.io);
    try testing.expect(!try second.tryLock(testing.io, .exclusive));
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), (try second.stat(testing.io)).permissions.toMode() & 0o777);
    first.close(testing.io);
    first_open = false;
    try testing.expect(try second.tryLock(testing.io, .exclusive));
}

test "POSIX accepts a 0700 lock without changing its owner-only permissions" {
    if (comptime !is_posix_desktop) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const lock = try tmp.dir.createFile(testing.io, Posix.lock_name, .{ .read = true });
    defer lock.close(testing.io);
    try lock.setPermissions(testing.io, .fromMode(0o700));
    _ = try Posix.lockDigest(lock, Posix.c.geteuid());
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), (try lock.stat(testing.io)).permissions.toMode() & 0o777);
}

test "POSIX verifies directory ownership, published address and socket permissions" {
    if (comptime !is_posix_desktop) return error.SkipZigTest;
    const io = testing.io;
    const uid = Posix.c.geteuid();
    var name: [48]u8 = undefined;
    const path = try std.fmt.bufPrint(&name, "/tmp/nsl-{d}-{x}", .{ Posix.c.getpid(), testing.random_seed });
    try std.Io.Dir.cwd().createDir(io, path, .fromMode(0o700));
    defer std.Io.Dir.cwd().deleteTree(io, path) catch {};
    try testing.expect(Posix.privateDirectory(io, path, uid));
    try testing.expect(!Posix.privateDirectory(io, path, uid ^ 1));
    const lock = try Posix.openLock(io, .{ .root = path });
    defer lock.close(io);
    try lock.setPermissions(io, .fromMode(0o644));
    try testing.expectError(error.InvalidLockFile, Posix.lockDigest(lock, uid ^ 1));
    try testing.expectEqual(@as(std.posix.mode_t, 0o644), (try lock.stat(io)).permissions.toMode() & 0o777);
    const digest = try Posix.lockDigest(lock, uid);
    const addr = try Posix.socketAddress(path, digest);
    try lock.writePositionalAll(io, addr.path[0..1], 0);
    try testing.expect(try Posix.publishedEndpoint(io, lock, digest, uid) == null);
    try lock.writePositionalAll(io, &addr.path, 0);
    const published = (try Posix.publishedEndpoint(io, lock, digest, uid)).?;
    try testing.expectEqualSlices(u8, &addr.path, &published.path);
    try testing.expect(try Posix.publishedEndpoint(io, lock, @splat(1), uid) == null);
    try testing.expect(try Posix.publishedEndpoint(io, lock, digest, uid ^ 1) == null);
    const fd = try Posix.listen(io, &addr);
    defer _ = Posix.c.close(fd);
    const stat = try std.Io.Dir.cwd().statFile(io, std.mem.sliceTo(&addr.path, 0), .{});
    try testing.expectEqual(.unix_domain_socket, stat.kind);
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
}

test "POSIX verifies both socket peers and reads a bounded EOF-delimited frame" {
    if (comptime !is_posix_desktop) return error.SkipZigTest;
    const c = Posix.c;
    const uid = c.geteuid();
    const cases = [_]struct { []const u8, Reply }{
        .{ request_magic ++ "/cwd\x00one\x00", .accepted },
        .{ request_magic ++ ("x" ** legacy_limit), .accepted },
        .{ request_magic ++ ("x" ** (legacy_limit + 1)), .too_large },
        .{ "NSL", .bad_request },
    };
    for (cases) |case| {
        var pair: [2]c_int = undefined;
        try testing.expect(c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair) == 0);
        defer for (pair) |fd| {
            _ = c.close(fd);
        };
        for (pair) |fd| {
            try testing.expect(Posix.trustedPeer(fd, uid));
            try testing.expect(!Posix.trustedPeer(fd, uid ^ 1));
        }
        var recorder: Recorder = .{ .answer = .accepted };
        const sender = try std.Thread.spawn(.{}, sendTestFrame, .{ pair[0], case[0] });
        defer sender.join();
        try testing.expectEqual(case[1], (try Posix.readRequest(pair[1], recorder.sink(), clock.monotonicMs() + 5_000)).?.code);
        if (case[1] == .accepted) try testing.expectEqualStrings(case[0][request_magic.len..], recorder.launch[0..recorder.launch_len]);
    }
}

fn sendTestFrame(fd: c_int, frame: []const u8) void {
    const deadline = clock.monotonicMs() + 5_000;
    defer _ = Posix.c.shutdown(fd, Posix.c.SHUT.WR);
    Posix.writeAll(fd, frame[0..2], deadline) catch return;
    std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch return;
    Posix.writeAll(fd, frame[2..], deadline) catch return;
}

test "NSL4 keeps only the latest received activation token for one host take" {
    const Fx = effects.Effects(union(enum) { event: effects.EffectChannelEvent });
    var fx = Fx.init(testing.allocator);
    defer fx.deinit();
    const saved = owner;
    defer owner = saved;
    owner = .{ .handle = fx.openChannel(.{ .key = 1, .on_event = Fx.channelMsg(.event) }) };
    defer if (owner.activation_token) |token| token.deinit();
    var core: CoreSink = .{ .io = testing.io };
    defer core.finish();
    const deadline = clock.monotonicMs() + notify_timeout_ms;
    var out: [128]u8 = undefined;
    var last_received: u64 = 0;
    for ([_][]const u8{ activationToken("xdg", "old"), activationToken(null, "startup") }) |token| {
        const frame = encodeRequest(&out, .nsl4, .{ .base = "/cwd\x00arg", .activation_token = token }, deadline);
        last_received = clock.monotonicMs();
        try testing.expectEqual(Reply.accepted, answer(frame, core.sink(), deadline).?.code);
        try testing.expectEqualStrings("/cwd\x00arg", fx.takeMsg().?.event.bytes);
        if (std.mem.eql(u8, token, "xdg")) try std.Io.sleep(testing.io, .fromMilliseconds(3), .awake);
    }
    const latest = takeActivationToken().?;
    defer latest.deinit();
    try testing.expectEqualStrings("startup", latest.bytes);
    try testing.expect(latest.received_ms >= last_received and latest.received_ms <= clock.monotonicMs());
    try testing.expect(takeActivationToken() == null);
    try testing.expectEqualStrings("xdg", activationToken("xdg", "startup"));
    try testing.expectEqualStrings("", activationToken(null, null));

    // A launcher with no activation metadata supersedes unused metadata too.
    for ([_][]const u8{ "unused", "" }) |token| {
        const frame = encodeRequest(&out, .nsl4, .{ .base = "/cwd", .activation_token = token }, deadline);
        try testing.expectEqual(Reply.accepted, answer(frame, core.sink(), deadline).?.code);
        try testing.expectEqualStrings("/cwd", fx.takeMsg().?.event.bytes);
    }
    try testing.expect(takeActivationToken() == null);
}

fn storeTestActivationToken(bytes: []const u8, received_ms: u64) !void {
    owner.lock();
    defer owner.unlock();
    if (owner.activation_token) |previous| previous.deinit();
    owner.activation_token = .{ .bytes = try std.heap.page_allocator.dupe(u8, bytes), .received_ms = received_ms };
}

test "the host takes an activation token once, and only while it is fresh" {
    const saved = owner;
    defer owner = saved;
    owner = .{};
    defer if (owner.activation_token) |token| token.deinit();
    var out: [64]u8 = undefined;
    const received: u64 = 1_000_000;

    // At exactly the age limit the token is still usable, once.
    try storeTestActivationToken("uuid_TIME0", received);
    try testing.expectEqual(@as(usize, 10), copyFreshActivationToken(&out, received + activation_token_max_age_ms));
    try testing.expectEqualStrings("uuid_TIME0", std.mem.sliceTo(&out, 0));
    try testing.expectEqual(@as(usize, 0), copyFreshActivationToken(&out, received + activation_token_max_age_ms));

    // One millisecond older is dropped, and the drop consumes it.
    try storeTestActivationToken("stale", received);
    try testing.expectEqual(@as(usize, 0), copyFreshActivationToken(&out, received + activation_token_max_age_ms + 1));
    try testing.expect(owner.activation_token == null);

    // The newest launch wins over one the host never presented for.
    try storeTestActivationToken("first", received);
    try storeTestActivationToken("second", received + 5);
    try testing.expectEqual(@as(usize, 6), copyFreshActivationToken(&out, received + 6));
    try testing.expectEqualStrings("second", std.mem.sliceTo(&out, 0));

    // A clock that reads earlier than the receipt (it never should) keeps it usable.
    try storeTestActivationToken("early", received);
    try testing.expectEqual(@as(usize, 5), copyFreshActivationToken(&out, received - 1));

    // Nothing to take.
    try testing.expectEqual(@as(usize, 0), copyFreshActivationToken(&out, received));
}

test "the host never gets a truncated or NUL-split activation token" {
    const saved = owner;
    defer owner = saved;
    owner = .{};
    defer if (owner.activation_token) |token| token.deinit();
    var out: [8]u8 = undefined;

    // Seven bytes plus the terminator fill the buffer exactly.
    try storeTestActivationToken("1234567", 0);
    try testing.expectEqual(@as(usize, 7), copyFreshActivationToken(&out, 0));
    try testing.expectEqualStrings("1234567", std.mem.sliceTo(&out, 0));

    // Eight bytes leave no room for the terminator: dropped, not cut.
    try storeTestActivationToken("12345678", 0);
    try testing.expectEqual(@as(usize, 0), copyFreshActivationToken(&out, 0));
    try testing.expect(owner.activation_token == null);

    try storeTestActivationToken("ab\x00cd", 0);
    try testing.expectEqual(@as(usize, 0), copyFreshActivationToken(&out, 0));
    try testing.expect(owner.activation_token == null);

    // The C entry point reads the real clock: a token received just now is fresh.
    try storeTestActivationToken("now", clock.monotonicMs());
    try testing.expectEqual(@as(usize, 3), takeHostActivationToken(&out, out.len));
    try testing.expectEqualStrings("now", std.mem.sliceTo(&out, 0));
}

test "macOS uses the Darwin user temp directory when TMPDIR is unusable" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const digest: Posix.Digest = @splat(1);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = Posix.darwinTemp(&buffer) orelse return error.SkipZigTest;
    const expected = try Posix.darwinTempEndpoint(testing.io, path, digest, Posix.c.geteuid());
    const actual = try Posix.endpointWithDirectory(testing.io, digest, Posix.c.geteuid(), "/");
    try testing.expectEqualStrings(&expected.path, &actual.path);
}

test "large launch data journals and feeds back through its replayed source" {
    const journal = @import("session_journal.zig");
    const Fx = effects.Effects(union(enum) { event: effects.EffectChannelEvent });
    const Capture = struct {
        buffer: []u8,
        encoded: []const u8 = "",

        fn write(context: *anyopaque, record: effects.EffectResultRecord) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.encoded = journal.encodeEffect(record, self.buffer) catch unreachable;
        }
    };
    const data = "/here\x00" ++ "a" ** (100 * 1024);
    var capture = Capture{ .buffer = try testing.allocator.alloc(u8, data.len + 1024) };
    defer testing.allocator.free(capture.buffer);
    const saved = owner;
    defer owner = saved;
    owner = .{ .owned = true };
    const fx = try testing.allocator.create(Fx);
    defer testing.allocator.destroy(fx);
    fx.* = Fx.init(testing.allocator);
    {
        defer fx.deinit();
        fx.bindJournal(.{ .context = &capture, .record_fn = Capture.write });
        const handle = fx.openChannel(.{ .key = 7, .on_event = Fx.channelMsg(.event) });
        try attach("", handle);
        try testing.expectEqual(Reply.accepted, postLaunch(testing.io, .{ .base = data }, 1, null).?);
        try testing.expectEqualStrings(data, fx.takeMsg().?.event.bytes);
    }
    const record = try journal.decodeEffect(capture.encoded);
    try testing.expect(!@import("replay_policy.zig").plan(null, record).damaged(2));
    fx.* = Fx.init(testing.allocator);
    defer fx.deinit();
    fx.armReplay();
    _ = fx.openChannel(.{ .key = 7, .on_event = Fx.channelMsg(.event) });
    try testing.expectError(error.ReplayDamagedRecord, fx.feedChannelEvent(7, .data, data, 0, 0));
    try fx.pushReplayChannelSource(.{ .kind = .channel_source, .key = 7, .code = 1, .payload = ([_]u8{source_name.len}) ++ source_name ++ "\x00\x00\x00\x00" });
    try testing.expectEqual(effects.EffectChannelSourceState.started, fx.startChannelSource(7, fx.channelHandle(7), source_name, "").state);
    try fx.feedChannelEvent(record.key, record.channel_kind, record.payload, record.dropped, record.channel_dropped_total);
    try testing.expectEqualStrings(data, fx.takeMsg().?.event.bytes);
    try fx.finishReplay();
}

test "NSL4 declares the complete payload length before its application record" {
    var out: [128]u8 = undefined;
    const frame = encodeRequest(&out, .nsl4, .{ .base = "/cwd\x00file", .activation_token = "demo" }, clock.monotonicMs() + notify_timeout_ms);
    try testing.expectEqual(@as(u32, "demo\x00/cwd\x00file".len), std.mem.readInt(u32, frame[12..16], .little));
}

test "POSIX interrupted NSL4 write never reaches the sink" {
    if (comptime !is_posix_desktop) return error.SkipZigTest;
    var frame_buf: [256]u8 = undefined;
    const deadline = clock.monotonicMs() + notify_timeout_ms;
    const frame = encodeRequest(&frame_buf, .nsl4, .{ .base = "/cwd\x00" ++ "example" ** 16 }, deadline);
    var pair: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), Posix.c.socketpair(Posix.c.AF.UNIX, Posix.c.SOCK.STREAM, 0, &pair));
    defer _ = Posix.c.close(pair[0]);
    defer _ = Posix.c.close(pair[1]);
    try Posix.writeAll(pair[0], frame[0 .. frame.len / 2], deadline);
    try testing.expectEqual(@as(c_int, 0), Posix.c.shutdown(pair[0], Posix.c.SHUT.WR));
    var recorder: Recorder = .{ .answer = .accepted };
    try testing.expectEqual(Reply.bad_request, (try Posix.readRequest(pair[1], recorder.sink(), deadline)).?.code);
    try testing.expectEqual(@as(usize, 0), recorder.launch_len);
}

test "unframed legacy deadlines admit only within five seconds of accept" {
    const Fx = effects.Effects(union(enum) { event: effects.EffectChannelEvent });
    var fx = Fx.init(testing.allocator);
    defer fx.deinit();
    const saved = owner;
    defer owner = saved;
    owner = .{ .handle = fx.openChannel(.{ .key = 1, .on_event = Fx.channelMsg(.event) }) };
    var core: CoreSink = .{ .io = testing.io };
    defer core.finish();
    for ([_]Protocol{ .nsl1, .nsl2, .nsl3 }) |protocol| {
        var out: [4 + legacy_limit]u8 = undefined;
        const deadline = clock.monotonicMs() + notify_timeout_ms;
        const frame = encodeRequest(&out, protocol, .{ .base = "a" ** legacy_limit }, deadline);
        try testing.expectEqual(Reply.accepted, answer(frame, core.sink(), deadline).?.code);
        _ = fx.takeMsg().?;
        // Same bytes on a connection accepted just over five seconds ago.
        try testing.expectEqual(Reply.not_listening, answer(frame, core.sink(), deadline - hold_ms - 1).?.code);
        try testing.expect(fx.takeMsg() == null);
    }
}

test "unsuccessful admission preserves the previous activation token" {
    const Fx = effects.Effects(union(enum) { event: effects.EffectChannelEvent });
    var fx = Fx.init(testing.allocator);
    defer fx.deinit();
    const saved = owner;
    defer owner = saved;
    const handle = fx.openChannel(.{ .key = 1, .on_event = Fx.channelMsg(.event), .max_pending = 1 });
    owner = .{ .handle = handle };
    defer if (owner.activation_token) |token| token.deinit();
    var core: CoreSink = .{ .io = testing.io };
    defer core.finish();
    const deadline = clock.monotonicMs() + notify_timeout_ms;
    try testing.expectEqual(Reply.accepted, core.sink().deliver(.{ .base = "/first", .activation_token = "keep" }, deadline).?.code);
    const received_ms = owner.activation_token.?.received_ms;
    for ([_]Reply{ .too_large, .queue_full, .not_listening }) |failure| {
        if (failure == .not_listening) owner.handle = null;
        const base: []const u8 = if (failure == .too_large) "a" ** (max_launch_bytes + 1) else "/next";
        const until = clock.monotonicMs() + reply_grace_ms + 45;
        try testing.expectEqual(failure, core.sink().deliver(.{ .base = base, .activation_token = "unused" }, until).?.code);
        try testing.expectEqualStrings("keep", owner.activation_token.?.bytes);
        try testing.expectEqual(received_ms, owner.activation_token.?.received_ms);
    }
}

test "draining a queue after the IPC cutoff never admits the retained record" {
    const Fx = effects.Effects(union(enum) { event: effects.EffectChannelEvent });
    var fx = Fx.init(testing.allocator);
    defer fx.deinit();
    const handle = fx.openChannel(.{ .key = 1, .on_event = Fx.channelMsg(.event), .max_pending = 1 });
    const saved = owner;
    defer owner = saved;
    owner = .{ .handle = handle };
    try testing.expectEqual(effects.ChannelHandle.PostResult.accepted, handle.post("full"));
    const LateDrain = struct {
        fn sleep(context: ?*anyopaque, _: std.Io.Timeout) std.Io.Cancelable!void {
            const queue: *Fx = @ptrCast(@alignCast(context.?));
            try std.Io.sleep(testing.io, .fromMilliseconds(100), .awake);
            _ = queue.takeMsg().?;
        }
    };
    var vtable = testing.io.vtable.*;
    vtable.sleep = LateDrain.sleep;
    const io: std.Io = .{ .vtable = &vtable, .userdata = &fx };
    const now = clock.monotonicMs();
    try testing.expectEqual(Reply.queue_full, deliverToCore(io, .{ .base = "/late" }, now + 50, now + notify_timeout_ms).?.code);
    try testing.expect(fx.takeMsg() == null);
    try testing.expectEqual(effects.ChannelHandle.PostResult.accepted, handle.post("next"));
    try testing.expectEqual(1, fx.takeMsg().?.event.dropped_total);
}

test "a confirmed launch retains its activation token after an application rejection" {
    const Fx = effects.Effects(union(enum) { event: effects.EffectChannelEvent });
    var fx = Fx.init(testing.allocator);
    defer fx.deinit();
    const saved = owner;
    defer owner = saved;
    owner = .{ .owned = true, .confirm = true, .handle = fx.openChannel(.{ .key = 1, .on_event = Fx.channelMsg(.event) }) };
    defer if (owner.activation_token) |token| token.deinit();
    const App = struct {
        fn reject(queue: *Fx) void {
            const deadline = clock.monotonicMs() + notify_timeout_ms;
            while (remainingMs(deadline) != null) {
                if (queue.takeMsg()) |msg| {
                    const record = parseLaunch(msg.event.bytes, true) catch unreachable;
                    _ = launchReply(record.token, false, "declined");
                    return;
                }
                std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch return;
            }
        }
    };
    const app = try std.Thread.spawn(.{}, App.reject, .{&fx});
    defer app.join();
    var core: CoreSink = .{ .io = testing.io };
    defer core.finish();
    try testing.expectEqual(Reply.rejected, core.sink().deliver(.{ .base = "/doc", .activation_token = "present" }, clock.monotonicMs() + notify_timeout_ms).?.code);
    const token = takeActivationToken().?;
    defer token.deinit();
    try testing.expectEqualStrings("present", token.bytes);
}

test "frontend accepts before subscription, retains the head until ack and queues macOS opens in order" {
    const saved = owner;
    defer owner = saved;
    owner = .{};
    var inbox: PageLaunches = .{ .allocator = testing.allocator };
    inbox.attachPage();
    defer inbox.deinit();
    const deadline = clock.monotonicMs() + 1000;
    const first = "/tmp/a\x00\x00中文\x00";
    try testing.expectEqual(Reply.accepted, deliverToCore(testing.io, .{ .base = first }, deadline, deadline).?.code);
    const large = try testing.allocator.alloc(u8, max_launch_bytes);
    defer testing.allocator.free(large);
    @memset(large, 'z');
    @memcpy(large[0..3], "/x\x00");
    try testing.expectEqual(Reply.accepted, deliverToCore(testing.io, .{ .base = large }, deadline, deadline).?.code);
    large[0] = 0;
    large[2] = 'b';
    try testing.expectEqual(OpenDrops{}, postOpenFields(testing.io, large, deadline));
    const one = inbox.next(null).?;
    try testing.expectEqualStrings(first, one.bytes);
    try testing.expectEqual(one.id, inbox.next(null).?.id);
    const two = inbox.next(one.id).?;
    try testing.expectEqual(max_launch_bytes, two.bytes.len);
    try testing.expectEqualStrings("/x\x00", two.bytes[0..3]);
    try testing.expectEqual(two.id, inbox.next(one.id).?.id);
    const three = inbox.next(two.id).?;
    try testing.expectEqualSlices(u8, large, three.bytes);
    try testing.expect(inbox.next(three.id) == null);
}

test "frontend limits pending launches to 64 and only a matching ack frees a slot" {
    const saved = owner;
    defer owner = saved;
    owner = .{};
    var inbox: PageLaunches = .{ .allocator = testing.allocator };
    inbox.attachPage();
    defer inbox.deinit();
    for (0..64) |_| try testing.expectEqual(Reply.accepted, deliverToCore(testing.io, .{ .base = "/first" }, 0, null).?.code);
    const head = inbox.next(null).?;
    _ = inbox.next(head.id + 1);
    try testing.expectEqual(Reply.queue_full, deliverToCore(testing.io, .{ .base = "/blocked" }, 0, null).?.code);
    try testing.expectEqual(head.id + 1, inbox.next(head.id).?.id);
    try testing.expectEqual(Reply.accepted, deliverToCore(testing.io, .{ .base = "/last" }, 0, null).?.code);
    for (0..63) |_| _ = inbox.next(inbox.next(null).?.id);
    try testing.expectEqualStrings("/last", inbox.next(null).?.bytes);
    try testing.expectEqual(@as(u64, 65), inbox.next(null).?.id);
}

test "frontend shares a 4 MiB byte budget across process and system opens until ack" {
    const saved = owner;
    defer owner = saved;
    owner = .{};
    var inbox: PageLaunches = .{ .allocator = testing.allocator };
    inbox.attachPage();
    defer inbox.deinit();
    const large = try testing.allocator.alloc(u8, max_launch_bytes);
    defer testing.allocator.free(large);
    @memset(large, 'a');
    for (0..16) |_| try testing.expectEqual(Reply.accepted, deliverToCore(testing.io, .{ .base = large }, 0, null).?.code);
    try testing.expectEqual(OpenDrops{ .queue_full = 1 }, postOpenFields(testing.io, "\x00/finder", 0));
    _ = inbox.next(inbox.next(null).?.id);
    try testing.expectEqual(OpenDrops{}, postOpenFields(testing.io, "\x00/finder", 0));
    try testing.expectEqual(Reply.queue_full, deliverToCore(testing.io, .{ .base = large }, 0, null).?.code);
}

test "full frontend queue retries until the IPC cutoff and returns exit code 5" {
    const saved = owner;
    defer owner = saved;
    owner = .{};
    var inbox: PageLaunches = .{ .allocator = testing.allocator };
    inbox.attachPage();
    defer inbox.deinit();
    for (0..64) |_| try testing.expectEqual(Reply.accepted, deliverToCore(testing.io, .{ .base = "/queued" }, 0, null).?.code);
    const cutoff = clock.monotonicMs() + 75;
    const response = deliverToCore(testing.io, .{ .base = "/late" }, cutoff, cutoff + reply_grace_ms).?;
    try testing.expectEqual(Reply.queue_full, response.code);
    try testing.expect(clock.monotonicMs() >= cutoff);
    var bytes: [reply_capacity]u8 = undefined;
    try testing.expectEqual(@as(u8, 5), decodeResponse(response.encode(&bytes)).result.exitCode());
}
