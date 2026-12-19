//! The Linux half of the updater (engine.zig) for apps that run as an
//! AppImage (`native package --target linux --appimage`). The AppImage
//! runtime starts the app with `APPIMAGE`, the file it runs from, and
//! `APPDIR`, where it mounted the image. A release is the new AppImage
//! itself, and, as electron-updater and Tauri do, the app replaces the
//! file in place, as the user, in the folder the user keeps it in:
//!
//!   <dir>/<name>                          the running AppImage
//!   <dir>/.<name>.native-update           a downloaded and checked release
//!   <dir>/.<name>.native-update-version   its version, once it is complete
//!   <dir>/.<name>.native-update-result    `updated <from> <to>`, for the next launch
//!
//! A release stages beside the AppImage, so putting it in place is one
//! rename on the same file system; the running runtime keeps the old file
//! open, so that is safe while the app runs. It happens when the app
//! restarts into the release or quits with it ready. Fetches go through
//! std.http.Client with the proxy the environment names.

const std = @import("std");
const builtin = @import("builtin");
const engine = @import("engine.zig");
const feed = @import("feed.zig");

const staged_suffix = ".native-update";
const version_suffix = ".native-update-version";
const result_suffix = ".native-update-result";
/// Linux's NAME_MAX: the longest name next to the AppImage, which the
/// AppImage's own name plus the longest suffix must fit.
const max_name_bytes: usize = 255;
const max_version_bytes: usize = 64;
const downgrade_prefix = "allow-downgrade ";
const MarkerBuffer = [max_version_bytes + downgrade_prefix.len + 1]u8;
/// A transfer that receives nothing for this long fails as `network`.
const idle_timeout_ms: u64 = 60_000;
const max_redirects: usize = 5;
/// How long the relaunch waits for this process to exit.
const relaunch_wait_ms: i32 = 60_000;

/// The ELF machine a release must be built for: this build's.
const elf_machine: u16 = switch (builtin.cpu.arch) {
    .x86_64 => 62,
    .aarch64 => 183,
    else => 0,
};

pub const Install = struct {
    dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    dir_len: usize = 0,
    name_buffer: [max_name_bytes]u8 = undefined,
    name_len: usize = 0,
    version_buffer: [max_version_bytes]u8 = undefined,
    version_len: usize = 0,
    /// The ELF machine a release must carry; 0 accepts any.
    machine: u16 = elf_machine,
    /// The environment the relaunched AppImage inherits, and the proxy
    /// settings fetches honor.
    environ: ?*const std.process.Environ.Map = null,
    unsupported: ?engine.Unsupported = .not_installed,

    /// The folder holding the AppImage.
    pub fn dir(self: *const Install) []const u8 {
        return self.dir_buffer[0..self.dir_len];
    }
    /// The AppImage's file name.
    pub fn name(self: *const Install) []const u8 {
        return self.name_buffer[0..self.name_len];
    }
    /// The running version.
    pub fn version(self: *const Install) []const u8 {
        return self.version_buffer[0..self.version_len];
    }
};

/// The hidden files beside the AppImage.
const Names = struct {
    staged_buffer: [max_name_bytes]u8 = undefined,
    staged_len: usize = 0,
    version_buffer: [max_name_bytes]u8 = undefined,
    version_len: usize = 0,
    result_buffer: [max_name_bytes]u8 = undefined,
    result_len: usize = 0,

    fn init(appimage_name: []const u8) error{NameTooLong}!Names {
        var names: Names = .{};
        names.staged_len = (std.fmt.bufPrint(&names.staged_buffer, ".{s}" ++ staged_suffix, .{appimage_name}) catch return error.NameTooLong).len;
        names.version_len = (std.fmt.bufPrint(&names.version_buffer, ".{s}" ++ version_suffix, .{appimage_name}) catch return error.NameTooLong).len;
        names.result_len = (std.fmt.bufPrint(&names.result_buffer, ".{s}" ++ result_suffix, .{appimage_name}) catch return error.NameTooLong).len;
        return names;
    }
    fn staged(self: *const Names) []const u8 {
        return self.staged_buffer[0..self.staged_len];
    }
    fn versionFile(self: *const Names) []const u8 {
        return self.version_buffer[0..self.version_len];
    }
    fn result(self: *const Names) []const u8 {
        return self.result_buffer[0..self.result_len];
    }
};

var install: Install = .{};

/// The backend for this process: `version` is the running version, which
/// the update records as the one it replaced, and `environ_map` the
/// process environment, which names the AppImage.
pub fn backend(version: []const u8, environ_map: *const std.process.Environ.Map) engine.Backend {
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var executable_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const executable: ?[]const u8 = if (std.process.executablePath(io, &executable_buffer)) |len| executable_buffer[0..len] else |_| null;
    install = detect(io, .{
        .appimage = environ_map.get("APPIMAGE"),
        .appdir = environ_map.get("APPDIR"),
        .executable = executable,
    }, version, dirWritable);
    install.environ = environ_map;
    return .{
        .context = &install,
        .eligibility = eligibility,
        .staged_version = stagedVersion,
        .take_last_update = takeLastUpdate,
        .fetch = fetch,
        .stage = stage,
        .discard = discard,
        .prepare_restart = prepareRestart,
        .install_on_exit = installOnExit,
    };
}

/// What the AppImage runtime told this process about itself.
pub const Environment = struct {
    /// `APPIMAGE`: the AppImage file the runtime started.
    appimage: ?[]const u8,
    /// `APPDIR`: where the runtime mounted (or extracted) the image.
    appdir: ?[]const u8,
    /// This process's executable, which an AppImage runs from inside
    /// `APPDIR`. A process that merely inherited the variables (an app
    /// started from a terminal that is itself an AppImage) runs from
    /// elsewhere and must not replace that other AppImage.
    executable: ?[]const u8,
};

/// Finds the AppImage this process runs from. Anything else (a
/// development build, the plain artifact directory, a distribution
/// package) reports `not_installed`. An AppImage that is a symbolic link,
/// or whose folder this user cannot write, reports `read_only`: the
/// rename that installs a release would replace the link, not the file
/// it names, or would fail.
pub fn detect(
    io: std.Io,
    environment: Environment,
    version: []const u8,
    writable: *const fn (io: std.Io, dir_path: []const u8) bool,
) Install {
    var result: Install = .{};
    result.version_len = copyInto(&result.version_buffer, version);
    const appimage = environment.appimage orelse return result;
    const appdir = environment.appdir orelse return result;
    const executable = environment.executable orelse return result;
    if (appdir.len == 0 or !std.fs.path.isAbsolute(appimage) or !std.fs.path.isAbsolute(appdir)) return result;
    if (!runsFrom(io, executable, appdir)) return result;
    const dir_path = std.fs.path.dirname(appimage) orelse return result;
    const file_name = std.fs.path.basename(appimage);
    if (file_name.len == 0 or dir_path.len > result.dir_buffer.len) return result;

    var parent = std.Io.Dir.cwd().openDir(io, dir_path, .{}) catch return result;
    defer parent.close(io);
    const stat = parent.statFile(io, file_name, .{ .follow_symlinks = false }) catch return result;
    switch (stat.kind) {
        .file => {},
        .sym_link => {
            result.unsupported = .read_only;
            return result;
        },
        else => return result,
    }
    _ = Names.init(file_name) catch {
        result.unsupported = .read_only;
        return result;
    };
    result.dir_len = copyInto(&result.dir_buffer, dir_path);
    result.name_len = copyInto(&result.name_buffer, file_name);
    result.unsupported = if (writable(io, dir_path)) null else .read_only;
    return result;
}

/// Whether `executable` lies inside `appdir`, comparing the canonical
/// path when the literal one does not match.
fn runsFrom(io: std.Io, executable: []const u8, appdir: []const u8) bool {
    if (isInside(executable, appdir)) return true;
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = std.Io.Dir.realPathFileAbsolute(io, appdir, &buffer) catch return false;
    return isInside(executable, buffer[0..length]);
}

fn isInside(child: []const u8, parent_path: []const u8) bool {
    var parent = parent_path;
    while (parent.len > 1 and std.fs.path.isSep(parent[parent.len - 1])) parent = parent[0 .. parent.len - 1];
    if (child.len <= parent.len or !std.mem.startsWith(u8, child, parent)) return false;
    return std.fs.path.isSep(child[parent.len]) or std.fs.path.isSep(parent[parent.len - 1]);
}

/// Whether this user may create and rename entries in `dir_path`.
fn dirWritable(io: std.Io, dir_path: []const u8) bool {
    std.Io.Dir.cwd().access(io, dir_path, .{ .write = true }) catch return false;
    return true;
}

fn get(context: *anyopaque) *Install {
    return @ptrCast(@alignCast(context));
}

fn eligibility(context: *anyopaque) ?engine.Unsupported {
    return get(context).unsupported;
}

fn stagedVersion(context: *anyopaque, output: []u8) ?[]const u8 {
    const self = get(context);
    if (self.unsupported != null) return null;
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    return stagedVersionIn(threaded.io(), self, output);
}

/// The staged release's version, when a complete release applicable to the
/// running one waits beside the AppImage. Anything else staged (an
/// interrupted download, a release this version already passed) is
/// removed.
pub fn stagedVersionIn(io: std.Io, self: *const Install, output: []u8) ?[]const u8 {
    const names = Names.init(self.name()) catch return null;
    var parent = std.Io.Dir.cwd().openDir(io, self.dir(), .{}) catch return null;
    defer parent.close(io);
    var buffer: MarkerBuffer = undefined;
    const staged = readStaged(io, parent, &names, self.version(), &buffer) orelse {
        removeStaged(io, parent, &names);
        return null;
    };
    return output[0..copyInto(output, staged)];
}

/// The version of a complete stage allowed to replace `installed`.
fn readStaged(io: std.Io, parent: std.Io.Dir, names: *const Names, installed: []const u8, buffer: *MarkerBuffer) ?[]const u8 {
    parent.access(io, names.staged(), .{}) catch return null;
    const text = parent.readFile(io, names.versionFile(), buffer) catch return null;
    if (text.len == buffer.len) return null;
    const marker = std.mem.trim(u8, text, " \r\n");
    const downgrade = std.mem.startsWith(u8, marker, downgrade_prefix);
    const staged = if (downgrade) marker[downgrade_prefix.len..] else marker;
    if (!(feed.versionApplies(installed, staged, downgrade) catch false)) return null;
    return staged;
}

fn removeStaged(io: std.Io, parent: std.Io.Dir, names: *const Names) void {
    parent.deleteFile(io, names.versionFile()) catch {};
    parent.deleteFile(io, names.staged()) catch {};
}

fn discard(context: *anyopaque) void {
    const self = get(context);
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    discardIn(threaded.io(), self);
}

pub fn discardIn(io: std.Io, self: *const Install) void {
    const names = Names.init(self.name()) catch return;
    var parent = std.Io.Dir.cwd().openDir(io, self.dir(), .{}) catch return;
    defer parent.close(io);
    removeStaged(io, parent, &names);
}

fn takeLastUpdate(context: *anyopaque, output: []u8) ?engine.InstallResult {
    const self = get(context);
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    return .{ .updated = takeLastUpdateIn(threaded.io(), self, output) orelse return null };
}

/// The update the previous launch applied, `<from> <to>`, reported once.
pub fn takeLastUpdateIn(io: std.Io, self: *const Install, output: []u8) ?[]const u8 {
    if (self.dir_len == 0) return null;
    const names = Names.init(self.name()) catch return null;
    var parent = std.Io.Dir.cwd().openDir(io, self.dir(), .{}) catch return null;
    defer parent.close(io);
    var buffer: [256]u8 = undefined;
    const text = parent.readFile(io, names.result(), &buffer) catch return null;
    parent.deleteFile(io, names.result()) catch {};
    const line = std.mem.trim(u8, text, " \r\n");
    const prefix = "updated ";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    return output[0..copyInto(output, line[prefix.len..])];
}

// ---------------------------------------------------------------------------
// Staging

fn stage(context: *anyopaque, release: *const engine.Release, policy: feed.UrlPolicy, progress: *engine.Progress) engine.StageError!void {
    const self = get(context);
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    return stageFrom(threaded.io(), self, release, policy, progress, .{ .context = self, .get = httpSource });
}

/// Where a release's bytes come from: the HTTP GET, or bytes a test
/// hands in.
pub const Source = struct {
    context: *anyopaque,
    get: *const fn (context: *anyopaque, url: []const u8, policy: feed.UrlPolicy, sink: Sink, progress: ?*engine.Progress) GetError!void,
};

fn httpSource(context: *anyopaque, url: []const u8, policy: feed.UrlPolicy, sink: Sink, progress: ?*engine.Progress) GetError!void {
    return getUrl(get(context).environ, url, policy, sink, progress);
}

/// Downloads the release beside the AppImage, holding it to the size and
/// SHA-256 its signed feed named, requires an AppImage (an ELF executable
/// for this machine carrying the type-2 AppImage magic), gives it the
/// running AppImage's permissions, and marks it complete with its
/// version. Any failure leaves nothing staged.
pub fn stageFrom(io: std.Io, self: *const Install, release: *const engine.Release, policy: feed.UrlPolicy, progress: *engine.Progress, source: Source) engine.StageError!void {
    const names = Names.init(self.name()) catch return error.Disk;
    var parent = std.Io.Dir.cwd().openDir(io, self.dir(), .{}) catch return error.Disk;
    defer parent.close(io);
    removeStaged(io, parent, &names);
    errdefer removeStaged(io, parent, &names);
    {
        // Created anew, never through a link someone left at the name.
        var file = parent.createFile(io, names.staged(), .{ .exclusive = true }) catch return error.Disk;
        defer file.close(io);
        var buffer: [64 * 1024]u8 = undefined;
        var writer = file.writer(io, &buffer);
        var sink: FileSink = .{ .file_writer = &writer, .limit = release.archive_bytes, .progress = progress };
        source.get(source.context, release.url(), policy, sink.writer(), progress) catch |err| return switch (err) {
            error.HttpStatus => error.HttpStatus,
            error.TooLarge => error.ArchiveSize,
            error.Cancelled => error.Cancelled,
            error.Disk => error.Disk,
            error.Network, error.InvalidUrl => error.Network,
        };
        writer.interface.flush() catch return error.Disk;
        if (sink.received != release.archive_bytes) return error.ArchiveSize;
        var digest: [32]u8 = undefined;
        sink.hasher.final(&digest);
        const actual = std.fmt.bytesToHex(digest, .lower);
        if (!std.crypto.timing_safe.eql([64]u8, actual, release.sha256)) return error.ArchiveDigest;
    }
    if (!isAppImage(io, parent, names.staged(), self.machine)) return error.ArchiveInvalid;
    if (comptime std.Io.File.Permissions.has_executable_bit) {
        const current = parent.statFile(io, self.name(), .{ .follow_symlinks = false }) catch return error.Disk;
        parent.setFilePermissions(io, names.staged(), current.permissions, .{}) catch return error.Disk;
    }
    var marker_buffer: MarkerBuffer = undefined;
    const marker = if (release.allow_downgrade)
        std.fmt.bufPrint(&marker_buffer, downgrade_prefix ++ "{s}", .{release.version()}) catch return error.Disk
    else
        release.version();
    parent.writeFile(io, .{ .sub_path = names.versionFile(), .data = marker }) catch return error.Disk;
}

/// An AppImage starts as a 64-bit little-endian ELF executable for
/// `machine` (0 accepts any) and carries "AI" 0x02 at offset 8.
fn isAppImage(io: std.Io, parent: std.Io.Dir, file_name: []const u8, machine: u16) bool {
    var file = parent.openFile(io, file_name, .{}) catch return false;
    defer file.close(io);
    var buffer: [64]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var header: [20]u8 = undefined;
    reader.interface.readSliceAll(&header) catch return false;
    return appImageHeaderMatches(&header, machine);
}

pub fn appImageHeaderMatches(header: *const [20]u8, machine: u16) bool {
    if (!std.mem.eql(u8, header[0..4], "\x7fELF")) return false;
    // ELFCLASS64, ELFDATA2LSB.
    if (header[4] != 2 or header[5] != 1) return false;
    if (!std.mem.eql(u8, header[8..11], "AI\x02")) return false;
    return machine == 0 or std.mem.readInt(u16, header[18..20], .little) == machine;
}

// ---------------------------------------------------------------------------
// Installing

const ApplyError = error{ NotStaged, Disk };

/// Moves the staged release over the AppImage and records the update for
/// the next launch. The rename replaces the directory entry in one step;
/// the running runtime keeps the old file open.
pub fn apply(io: std.Io, self: *const Install) ApplyError!void {
    const names = Names.init(self.name()) catch return error.Disk;
    var parent = std.Io.Dir.cwd().openDir(io, self.dir(), .{}) catch return error.Disk;
    defer parent.close(io);
    var version_buffer: MarkerBuffer = undefined;
    const to = readStaged(io, parent, &names, self.version(), &version_buffer) orelse return error.NotStaged;
    // Still a file of its own, never a link the rename would replace.
    const current = parent.statFile(io, self.name(), .{ .follow_symlinks = false }) catch return error.Disk;
    if (current.kind != .file) return error.Disk;
    parent.rename(names.staged(), parent, self.name(), io) catch return error.Disk;
    parent.deleteFile(io, names.versionFile()) catch {};
    var result_buffer: [16 + 2 * max_version_bytes]u8 = undefined;
    const line = std.fmt.bufPrint(&result_buffer, "updated {s} {s}\n", .{ self.version(), to }) catch return;
    parent.writeFile(io, .{ .sub_path = names.result(), .data = line }) catch {};
}

fn installOnExit(context: *anyopaque) void {
    const self = get(context);
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    apply(threaded.io(), self) catch {};
}

/// Installs the release, then starts the new AppImage once this process
/// has exited. A release that cannot be installed leaves the AppImage as
/// it was and answers false, so the app keeps running.
fn prepareRestart(context: *anyopaque) bool {
    if (comptime builtin.os.tag != .linux) return false;
    const self = get(context);
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    // Everything the relaunch needs is allocated first, so a failure
    // here leaves the AppImage untouched.
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const relaunch = Relaunch.init(arena.allocator(), self) catch return false;
    apply(threaded.io(), self) catch return false;
    return relaunch.start();
}

/// The environment the relaunched AppImage starts with: this process's,
/// without the variables its runtime sets for the image it mounts.
pub fn relaunchEnvironment(allocator: std.mem.Allocator, environ: ?*const std.process.Environ.Map) ![:null]?[*:0]const u8 {
    const runtime_variables = [_][]const u8{ "APPIMAGE", "APPDIR", "ARGV0", "OWD" };
    var entries: std.ArrayList(?[*:0]const u8) = .empty;
    if (environ) |map| {
        var iterator = map.iterator();
        next: while (iterator.next()) |entry| {
            for (runtime_variables) |variable| {
                if (std.mem.eql(u8, entry.key_ptr.*, variable)) continue :next;
            }
            const line = try std.fmt.allocPrintSentinel(allocator, "{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* }, 0);
            try entries.append(allocator, line.ptr);
        }
    }
    return entries.toOwnedSliceSentinel(allocator, null);
}

/// Starts the new AppImage in a session of its own once this process has
/// exited: a forked child holds the read end of a pipe whose only write
/// end this process keeps (close-on-exec), so the pipe's hang-up is this
/// process's exit. Starting only then keeps a single-instance app from
/// handing the new launch to the instance that is quitting. An app that
/// has not exited within a minute keeps running, and its updated AppImage
/// starts at the next launch instead.
const Relaunch = struct {
    path: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,

    fn init(allocator: std.mem.Allocator, self: *const Install) !Relaunch {
        const path = try std.fs.path.joinZ(allocator, &.{ self.dir(), self.name() });
        const argv = try allocator.allocSentinel(?[*:0]const u8, 1, null);
        argv[0] = path.ptr;
        const envp = try relaunchEnvironment(allocator, self.environ);
        return .{ .path = path.ptr, .argv = argv.ptr, .envp = envp.ptr };
    }

    fn start(self: *const Relaunch) bool {
        if (comptime builtin.os.tag != .linux) return false;
        const linux = std.os.linux;
        var pipe: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })) != .SUCCESS) return false;
        // The read end belongs to the child alone.
        defer _ = linux.close(pipe[0]);
        const null_rc = linux.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        if (linux.errno(null_rc) != .SUCCESS) {
            _ = linux.close(pipe[1]);
            return false;
        }
        const null_fd: i32 = @intCast(null_rc);
        defer _ = linux.close(null_fd);
        const pid = linux.fork();
        if (linux.errno(pid) != .SUCCESS) {
            _ = linux.close(pipe[1]);
            return false;
        }
        if (pid == 0) waitThenExec(self, pipe[0], null_fd);
        // pipe[1] stays open until this process exits.
        return true;
    }

    /// The forked child: only system calls from here on, no allocation.
    fn waitThenExec(self: *const Relaunch, wait_fd: i32, null_fd: i32) noreturn {
        const linux = std.os.linux;
        _ = linux.setsid();
        const empty = linux.sigemptyset();
        _ = linux.sigprocmask(linux.SIG.SETMASK, &empty, null);
        // Above the standard descriptors before those are replaced.
        const wait = aboveStdio(wait_fd);
        const devnull = aboveStdio(null_fd);
        _ = linux.dup2(devnull, 0);
        _ = linux.dup2(devnull, 1);
        _ = linux.dup2(devnull, 2);
        // Nothing else this process holds goes along: not the old image's
        // keep-alive pipe, which would keep its mount for the life of the
        // new app, nor this process's write end of the wait pipe.
        closeAbove(2, wait);
        var poll_fds = [1]linux.pollfd{.{ .fd = wait, .events = linux.POLL.IN, .revents = 0 }};
        while (true) {
            const ready = linux.poll(&poll_fds, 1, relaunch_wait_ms);
            switch (linux.errno(ready)) {
                .SUCCESS => if (ready == 0) linux.exit_group(0) else break,
                .INTR => continue,
                else => linux.exit_group(1),
            }
        }
        _ = linux.close(wait);
        _ = linux.execve(self.path, self.argv, self.envp);
        linux.exit_group(127);
    }

    fn aboveStdio(fd: i32) i32 {
        const linux = std.os.linux;
        if (fd > 2) return fd;
        const moved = linux.fcntl(fd, linux.F.DUPFD, 3);
        if (linux.errno(moved) != .SUCCESS) linux.exit_group(1);
        return @intCast(moved);
    }

    /// Closes every descriptor above `low` except `keep`.
    fn closeAbove(low: i32, keep: i32) void {
        const linux = std.os.linux;
        const last = std.math.maxInt(i32);
        const flags: linux.CLOSE_RANGE = .{ .UNSHARE = false, .CLOEXEC = false };
        if (keep > low + 1) _ = linux.close_range(low + 1, keep - 1, flags);
        if (linux.errno(linux.close_range(keep + 1, last, flags)) == .SUCCESS) return;
        // Before Linux 5.9: every descriptor the limit allows.
        var limit: linux.rlimit = undefined;
        const ceiling: i32 = if (linux.errno(linux.getrlimit(.NOFILE, &limit)) == .SUCCESS)
            @intCast(@min(limit.cur, 1 << 16))
        else
            1024;
        var fd: i32 = low + 1;
        while (fd < ceiling) : (fd += 1) {
            if (fd != keep) _ = linux.close(fd);
        }
    }
};

// ---------------------------------------------------------------------------
// HTTP

fn fetch(context: *anyopaque, url: []const u8, policy: feed.UrlPolicy, output: []u8) engine.FetchError![]const u8 {
    var sink: BufferSink = .{ .buffer = output };
    getUrl(get(context).environ, url, policy, sink.writer(), null) catch |err| return switch (err) {
        error.HttpStatus => error.HttpStatus,
        error.TooLarge => error.TooLarge,
        else => error.Network,
    };
    return output[0..sink.len];
}

pub const Sink = struct {
    context: *anyopaque,
    write: *const fn (context: *anyopaque, bytes: []const u8) GetError!void,
};

const BufferSink = struct {
    buffer: []u8,
    len: usize = 0,

    fn writer(self: *BufferSink) Sink {
        return .{ .context = self, .write = write };
    }
    fn write(context: *anyopaque, bytes: []const u8) GetError!void {
        const self: *BufferSink = @ptrCast(@alignCast(context));
        if (bytes.len > self.buffer.len - self.len) return error.TooLarge;
        @memcpy(self.buffer[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }
};

const FileSink = struct {
    file_writer: *std.Io.File.Writer,
    limit: u64,
    progress: *engine.Progress,
    received: u64 = 0,
    hasher: std.crypto.hash.sha2.Sha256 = .init(.{}),

    fn writer(self: *FileSink) Sink {
        return .{ .context = self, .write = write };
    }
    fn write(context: *anyopaque, bytes: []const u8) GetError!void {
        const self: *FileSink = @ptrCast(@alignCast(context));
        if (bytes.len > self.limit - self.received) return error.TooLarge;
        self.file_writer.interface.writeAll(bytes) catch return error.Disk;
        self.hasher.update(bytes);
        self.received += bytes.len;
        self.progress.report(self.received);
    }
};

pub const GetError = error{ Network, HttpStatus, TooLarge, Cancelled, Disk, InvalidUrl };

/// GETs `url` and streams the body to `sink`. Each URL, the first and
/// every redirect's, is held to `policy`, so a transfer never leaves
/// HTTPS (or, when testing, loopback http://). The exchange runs as a
/// cancelable task: `progress` can stop it, and one that receives
/// nothing for a minute fails as `network`.
fn getUrl(environ: ?*const std.process.Environ.Map, url: []const u8, policy: feed.UrlPolicy, sink: Sink, progress: ?*engine.Progress) GetError!void {
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var exchange: Exchange = .{ .environ = environ, .url = url, .policy = policy, .sink = sink };
    var future = io.concurrent(Exchange.run, .{ &exchange, io }) catch return error.Network;
    var seen: u64 = 0;
    var quiet_since = std.Io.Clock.Timestamp.now(io, .awake);
    while (!exchange.done.load(.acquire)) {
        if (progress) |active| {
            if (active.cancelled()) {
                future.cancel(io) catch {};
                return error.Cancelled;
            }
        }
        const activity = exchange.activity.load(.acquire);
        if (activity != seen) {
            seen = activity;
            quiet_since = std.Io.Clock.Timestamp.now(io, .awake);
        } else if (@as(u64, @intCast(@max(0, quiet_since.untilNow(io).raw.toMilliseconds()))) >= idle_timeout_ms) {
            future.cancel(io) catch {};
            return error.Network;
        }
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(20), .awake) catch {};
    }
    return future.await(io);
}

const Exchange = struct {
    environ: ?*const std.process.Environ.Map,
    url: []const u8,
    policy: feed.UrlPolicy,
    sink: Sink,
    /// Bytes received so far, which the supervisor watches for stalls.
    activity: std.atomic.Value(u64) = .init(0),
    done: std.atomic.Value(bool) = .init(false),

    fn run(exchange: *Exchange, io: std.Io) GetError!void {
        defer exchange.done.store(true, .release);
        return exchange.transfer(io);
    }

    fn transfer(exchange: *Exchange, io: std.Io) GetError!void {
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        var client: std.http.Client = .{ .allocator = std.heap.page_allocator, .io = io };
        defer client.deinit();
        if (exchange.environ) |map| client.initDefaultProxies(arena.allocator(), map) catch return error.Network;
        var url_buffers: [2][feed.max_archive_url_bytes]u8 = undefined;
        var current: []const u8 = exchange.url;
        var redirects: usize = 0;
        while (true) {
            if (!feed.urlAllowed(current, exchange.policy)) return error.InvalidUrl;
            const uri = std.Uri.parse(current) catch return error.InvalidUrl;
            var request = client.request(.GET, uri, .{
                .keep_alive = false,
                .redirect_behavior = .unhandled,
                .headers = .{ .user_agent = .{ .override = "native-sdk-updater" } },
            }) catch return error.Network;
            defer request.deinit();
            // The bytes as they are: the archive's digest covers them.
            request.accept_encoding = @splat(false);
            request.accept_encoding[@intFromEnum(std.http.ContentEncoding.identity)] = true;
            request.sendBodiless() catch return error.Network;
            var response = request.receiveHead(&.{}) catch return error.Network;
            if (response.head.status.class() == .redirect) {
                if (redirects == max_redirects) return error.Network;
                const location = response.head.location orelse return error.HttpStatus;
                current = resolveRedirect(current, location, &url_buffers[redirects % 2]) catch return error.InvalidUrl;
                redirects += 1;
                continue;
            }
            if (response.head.status != .ok) return error.HttpStatus;
            var transfer_buffer: [16 * 1024]u8 = undefined;
            const reader = response.reader(&transfer_buffer);
            var chunk: [64 * 1024]u8 = undefined;
            var received: u64 = 0;
            while (true) {
                const count = reader.readSliceShort(&chunk) catch return error.Network;
                if (count == 0) return;
                received += count;
                exchange.activity.store(received, .release);
                try exchange.sink.write(exchange.sink.context, chunk[0..count]);
                if (count < chunk.len) return;
            }
        }
    }
};

/// `location`, a redirect's target, resolved against `base`.
pub fn resolveRedirect(base: []const u8, location: []const u8, output: []u8) ![]const u8 {
    const base_uri = try std.Uri.parse(base);
    var aux_buffer: [2 * feed.max_archive_url_bytes]u8 = undefined;
    if (location.len > feed.max_archive_url_bytes) return error.NoSpaceLeft;
    @memcpy(aux_buffer[0..location.len], location);
    var aux: []u8 = &aux_buffer;
    const resolved = try base_uri.resolveInPlace(location.len, &aux);
    var writer = std.Io.Writer.fixed(output);
    resolved.writeToStream(&writer, .{ .scheme = true, .authority = true, .path = true, .query = true }) catch return error.NoSpaceLeft;
    return writer.buffered();
}

fn copyInto(buffer: []u8, value: []const u8) usize {
    const length = @min(buffer.len, value.len);
    @memcpy(buffer[0..length], value[0..length]);
    return length;
}

// ---------------------------------------------------------------------------
// Tests

test "the backend compiles for every Linux build" {
    if (comptime builtin.os.tag == .linux) _ = &backend;
}

const TestTree = struct {
    tmp: std.testing.TmpDir,
    root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    root_len: usize = 0,

    fn init() !TestTree {
        var tree: TestTree = .{ .tmp = std.testing.tmpDir(.{}) };
        errdefer tree.tmp.cleanup();
        tree.root_len = try tree.tmp.dir.realPath(std.testing.io, &tree.root_buffer);
        try tree.tmp.dir.createDirPath(std.testing.io, "apps");
        try tree.tmp.dir.createDirPath(std.testing.io, "mount/bin");
        return tree;
    }
    fn deinit(self: *TestTree) void {
        self.tmp.cleanup();
    }
    fn path(self: *const TestTree, buffer: []u8, sub_path: []const u8) []const u8 {
        return std.fmt.bufPrint(buffer, "{s}{c}{s}", .{ self.root_buffer[0..self.root_len], std.fs.path.sep, sub_path }) catch unreachable;
    }
    /// An AppImage at apps/Demo.AppImage started from mount/.
    fn detectApp(self: *const TestTree, writable: *const fn (std.Io, []const u8) bool) Install {
        var appimage: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var appdir: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var executable: [std.Io.Dir.max_path_bytes]u8 = undefined;
        return detect(std.testing.io, .{
            .appimage = self.path(&appimage, "apps" ++ std.fs.path.sep_str ++ "Demo.AppImage"),
            .appdir = self.path(&appdir, "mount"),
            .executable = self.path(&executable, "mount" ++ std.fs.path.sep_str ++ "bin" ++ std.fs.path.sep_str ++ "demo"),
        }, "1.0.0", writable);
    }
};

fn alwaysWritable(_: std.Io, _: []const u8) bool {
    return true;
}

fn neverWritable(_: std.Io, _: []const u8) bool {
    return false;
}

/// A 64-byte stand-in for an AppImage: an ELF header for `machine` with
/// the type-2 magic, then filler.
fn fakeAppImage(machine: u16, fill: u8) [64]u8 {
    var bytes = [_]u8{fill} ** 64;
    @memcpy(bytes[0..4], "\x7fELF");
    bytes[4] = 2;
    bytes[5] = 1;
    bytes[6] = 1;
    bytes[7] = 0;
    @memcpy(bytes[8..11], "AI\x02");
    std.mem.writeInt(u16, bytes[18..20], machine, .little);
    return bytes;
}

const BytesSource = struct {
    bytes: []const u8,
    fail_with: ?GetError = null,

    fn source(self: *BytesSource) Source {
        return .{ .context = self, .get = getBytes };
    }
    fn getBytes(context: *anyopaque, url: []const u8, policy: feed.UrlPolicy, sink: Sink, progress: ?*engine.Progress) GetError!void {
        _ = url;
        _ = policy;
        _ = progress;
        const self: *BytesSource = @ptrCast(@alignCast(context));
        var rest = self.bytes;
        // In pieces, as a transfer arrives.
        while (rest.len > 0) {
            const piece = @min(rest.len, 24);
            try sink.write(sink.context, rest[0..piece]);
            rest = rest[piece..];
        }
        if (self.fail_with) |err| return err;
    }
};

fn testRelease(release: *engine.Release, bytes: []const u8, version: []const u8) void {
    release.* = .{};
    release.version_len = copyInto(&release.version_buffer, version);
    release.url_len = copyInto(&release.url_buffer, "https://example.com/Demo-1.1.0.AppImage");
    release.archive_bytes = bytes.len;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    release.sha256 = std.fmt.bytesToHex(digest, .lower);
}

fn exists(dir: std.Io.Dir, sub_path: []const u8) bool {
    dir.access(std.testing.io, sub_path, .{}) catch return false;
    return true;
}

test "an AppImage the runtime started is found, and anything else says why it cannot update" {
    var tree = try TestTree.init();
    defer tree.deinit();
    const io = std.testing.io;
    const old = fakeAppImage(elf_machine, 'o');
    try tree.tmp.dir.writeFile(io, .{ .sub_path = "apps/Demo.AppImage", .data = &old });

    const found = tree.detectApp(alwaysWritable);
    try std.testing.expectEqual(@as(?engine.Unsupported, null), found.unsupported);
    try std.testing.expectEqualStrings("Demo.AppImage", found.name());
    try std.testing.expect(std.mem.endsWith(u8, found.dir(), "apps"));
    try std.testing.expectEqualStrings("1.0.0", found.version());

    // A folder this user cannot write.
    try std.testing.expectEqual(@as(?engine.Unsupported, .read_only), tree.detectApp(neverWritable).unsupported);

    var appimage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var appdir: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var executable: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const appimage_path = tree.path(&appimage, "apps" ++ std.fs.path.sep_str ++ "Demo.AppImage");
    const appdir_path = tree.path(&appdir, "mount");
    const executable_path = tree.path(&executable, "mount" ++ std.fs.path.sep_str ++ "bin" ++ std.fs.path.sep_str ++ "demo");
    // No runtime variables: a development build or the plain artifact.
    try std.testing.expectEqual(@as(?engine.Unsupported, .not_installed), detect(io, .{ .appimage = null, .appdir = null, .executable = executable_path }, "1.0.0", alwaysWritable).unsupported);
    try std.testing.expectEqual(@as(?engine.Unsupported, .not_installed), detect(io, .{ .appimage = appimage_path, .appdir = null, .executable = executable_path }, "1.0.0", alwaysWritable).unsupported);
    try std.testing.expectEqual(@as(?engine.Unsupported, .not_installed), detect(io, .{ .appimage = "Demo.AppImage", .appdir = appdir_path, .executable = executable_path }, "1.0.0", alwaysWritable).unsupported);
    // Variables inherited from another AppImage: this executable runs
    // from somewhere else.
    var elsewhere: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try std.testing.expectEqual(@as(?engine.Unsupported, .not_installed), detect(io, .{ .appimage = appimage_path, .appdir = appdir_path, .executable = tree.path(&elsewhere, "mount-other" ++ std.fs.path.sep_str ++ "demo") }, "1.0.0", alwaysWritable).unsupported);
    // APPIMAGE naming a folder or nothing at all.
    var folder: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try std.testing.expectEqual(@as(?engine.Unsupported, .not_installed), detect(io, .{ .appimage = tree.path(&folder, "apps"), .appdir = appdir_path, .executable = executable_path }, "1.0.0", alwaysWritable).unsupported);
    var missing: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try std.testing.expectEqual(@as(?engine.Unsupported, .not_installed), detect(io, .{ .appimage = tree.path(&missing, "apps" ++ std.fs.path.sep_str ++ "Gone.AppImage"), .appdir = appdir_path, .executable = executable_path }, "1.0.0", alwaysWritable).unsupported);
}

test "an AppImage reached through a symbolic link is read-only" {
    var tree = try TestTree.init();
    defer tree.deinit();
    const io = std.testing.io;
    const old = fakeAppImage(elf_machine, 'o');
    try tree.tmp.dir.writeFile(io, .{ .sub_path = "apps/Real.AppImage", .data = &old });
    // Creating links needs a privilege Windows grants only some accounts.
    tree.tmp.dir.symLink(io, "Real.AppImage", "apps/Demo.AppImage", .{}) catch return error.SkipZigTest;
    try std.testing.expectEqual(@as(?engine.Unsupported, .read_only), tree.detectApp(alwaysWritable).unsupported);
}

test "a folder the user cannot write is read-only" {
    if (comptime !std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var tree = try TestTree.init();
    defer tree.deinit();
    const io = std.testing.io;
    const old = fakeAppImage(elf_machine, 'o');
    try tree.tmp.dir.writeFile(io, .{ .sub_path = "apps/Demo.AppImage", .data = &old });
    var apps = try tree.tmp.dir.openDir(io, "apps", .{ .iterate = true });
    defer apps.close(io);
    try apps.setPermissions(io, .fromMode(0o555));
    defer apps.setPermissions(io, .fromMode(0o755)) catch {};
    var appimage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // root writes anywhere.
    if (dirWritable(io, std.fs.path.dirname(tree.path(&appimage, "apps" ++ std.fs.path.sep_str ++ "Demo.AppImage")).?)) return error.SkipZigTest;
    try std.testing.expectEqual(@as(?engine.Unsupported, .read_only), tree.detectApp(dirWritable).unsupported);
}

test "a release stages beside the AppImage, installs by rename and reports once" {
    // Staging reports progress to the process-wide engine; start it clean.
    engine.configure(.{ .version = "1.0.0" });
    var tree = try TestTree.init();
    defer tree.deinit();
    const io = std.testing.io;
    const old = fakeAppImage(elf_machine, 'o');
    try tree.tmp.dir.writeFile(io, .{ .sub_path = "apps/Demo.AppImage", .data = &old });
    if (comptime std.Io.File.Permissions.has_executable_bit) {
        try tree.tmp.dir.setFilePermissions(io, "apps/Demo.AppImage", .fromMode(0o750), .{});
    }
    var found = tree.detectApp(alwaysWritable);
    found.machine = elf_machine;

    const new = fakeAppImage(elf_machine, 'n');
    var release: engine.Release = undefined;
    testRelease(&release, &new, "1.1.0");
    var source: BytesSource = .{ .bytes = &new };
    var progress: engine.Progress = .{};
    try stageFrom(io, &found, &release, .{}, &progress, source.source());

    var apps = try tree.tmp.dir.openDir(io, "apps", .{});
    defer apps.close(io);
    try std.testing.expect(exists(apps, ".Demo.AppImage.native-update"));
    var output: [64]u8 = undefined;
    try std.testing.expectEqualStrings("1.1.0", stagedVersionIn(io, &found, &output).?);
    if (comptime std.Io.File.Permissions.has_executable_bit) {
        const staged = try apps.statFile(io, ".Demo.AppImage.native-update", .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o750), staged.permissions.toMode() & 0o777);
    }

    try apply(io, &found);
    var installed_buffer: [64]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &new, try apps.readFile(io, "Demo.AppImage", &installed_buffer));
    try std.testing.expect(!exists(apps, ".Demo.AppImage.native-update"));
    try std.testing.expect(!exists(apps, ".Demo.AppImage.native-update-version"));
    try std.testing.expectEqual(@as(?[]const u8, null), stagedVersionIn(io, &found, &output));
    // Nothing left to install.
    try std.testing.expectError(error.NotStaged, apply(io, &found));

    // The next launch, of 1.1.0, reports the update once.
    try std.testing.expectEqualStrings("1.0.0 1.1.0", takeLastUpdateIn(io, &found, &output).?);
    try std.testing.expectEqual(@as(?[]const u8, null), takeLastUpdateIn(io, &found, &output));
}

test "a release that is not the signed AppImage for this machine stages nothing" {
    engine.configure(.{ .version = "1.0.0" });
    var tree = try TestTree.init();
    defer tree.deinit();
    const io = std.testing.io;
    const old = fakeAppImage(62, 'o');
    try tree.tmp.dir.writeFile(io, .{ .sub_path = "apps/Demo.AppImage", .data = &old });
    var found = tree.detectApp(alwaysWritable);
    found.machine = 62;
    var apps = try tree.tmp.dir.openDir(io, "apps", .{});
    defer apps.close(io);
    var progress: engine.Progress = .{};
    var release: engine.Release = undefined;

    const Case = struct { bytes: [64]u8, size: ?u64 = null, digest_of: ?[]const u8 = null, expected: engine.StageError };
    var not_elf = fakeAppImage(62, 'x');
    not_elf[0] = 'M';
    var no_magic = fakeAppImage(62, 'x');
    no_magic[10] = 0x01;
    const cases = [_]Case{
        .{ .bytes = not_elf, .expected = error.ArchiveInvalid },
        .{ .bytes = no_magic, .expected = error.ArchiveInvalid },
        // Built for aarch64.
        .{ .bytes = fakeAppImage(183, 'x'), .expected = error.ArchiveInvalid },
        // Larger than the feed signed.
        .{ .bytes = fakeAppImage(62, 'x'), .size = 32, .expected = error.ArchiveSize },
        // Smaller than the feed signed.
        .{ .bytes = fakeAppImage(62, 'x'), .size = 65, .expected = error.ArchiveSize },
        // Not the bytes the feed signed.
        .{ .bytes = fakeAppImage(62, 'x'), .digest_of = "something else", .expected = error.ArchiveDigest },
    };
    for (cases) |case| {
        testRelease(&release, &case.bytes, "1.1.0");
        if (case.size) |size| release.archive_bytes = size;
        if (case.digest_of) |other| {
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(other, &digest, .{});
            release.sha256 = std.fmt.bytesToHex(digest, .lower);
        }
        var source: BytesSource = .{ .bytes = &case.bytes };
        try std.testing.expectError(case.expected, stageFrom(io, &found, &release, .{}, &progress, source.source()));
        try std.testing.expect(!exists(apps, ".Demo.AppImage.native-update"));
        try std.testing.expect(!exists(apps, ".Demo.AppImage.native-update-version"));
    }

    // A transfer that fails part way.
    const good = fakeAppImage(62, 'g');
    testRelease(&release, &good, "1.1.0");
    var failing: BytesSource = .{ .bytes = good[0..30], .fail_with = error.Network };
    try std.testing.expectError(error.Network, stageFrom(io, &found, &release, .{}, &progress, failing.source()));
    try std.testing.expect(!exists(apps, ".Demo.AppImage.native-update"));
    var output: [64]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), stagedVersionIn(io, &found, &output));
    var installed_buffer: [64]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &old, try apps.readFile(io, "Demo.AppImage", &installed_buffer));
}

test "a staged release no newer than the running version is dropped, and discard removes one" {
    var tree = try TestTree.init();
    defer tree.deinit();
    const io = std.testing.io;
    const old = fakeAppImage(elf_machine, 'o');
    try tree.tmp.dir.writeFile(io, .{ .sub_path = "apps/Demo.AppImage", .data = &old });
    const found = tree.detectApp(alwaysWritable);
    var apps = try tree.tmp.dir.openDir(io, "apps", .{});
    defer apps.close(io);
    var output: [64]u8 = undefined;

    // An interrupted download, never marked complete.
    try apps.writeFile(io, .{ .sub_path = ".Demo.AppImage.native-update", .data = "partial" });
    try std.testing.expectEqual(@as(?[]const u8, null), stagedVersionIn(io, &found, &output));
    try std.testing.expect(!exists(apps, ".Demo.AppImage.native-update"));

    // The running version replaced by hand with the version staged.
    try apps.writeFile(io, .{ .sub_path = ".Demo.AppImage.native-update", .data = &old });
    try apps.writeFile(io, .{ .sub_path = ".Demo.AppImage.native-update-version", .data = "1.0.0" });
    try std.testing.expectEqual(@as(?[]const u8, null), stagedVersionIn(io, &found, &output));
    try std.testing.expect(!exists(apps, ".Demo.AppImage.native-update"));
    try std.testing.expect(!exists(apps, ".Demo.AppImage.native-update-version"));

    try apps.writeFile(io, .{ .sub_path = ".Demo.AppImage.native-update", .data = &old });
    try apps.writeFile(io, .{ .sub_path = ".Demo.AppImage.native-update-version", .data = "1.2.0" });
    try std.testing.expectEqualStrings("1.2.0", stagedVersionIn(io, &found, &output).?);
    discardIn(io, &found);
    try std.testing.expect(!exists(apps, ".Demo.AppImage.native-update"));
    try std.testing.expect(!exists(apps, ".Demo.AppImage.native-update-version"));
}

test "the relaunched AppImage inherits the environment without the runtime's variables" {
    const allocator = std.testing.allocator;
    var map: std.process.Environ.Map = .init(allocator);
    defer map.deinit();
    try map.put("HOME", "/home/demo");
    try map.put("APPIMAGE", "/home/demo/Apps/Demo.AppImage");
    try map.put("APPDIR", "/tmp/.mount_Demo");
    try map.put("ARGV0", "Demo.AppImage");
    try map.put("OWD", "/home/demo");
    try map.put("LANG", "C.UTF-8");
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const block = try relaunchEnvironment(arena.allocator(), &map);
    try std.testing.expectEqual(@as(usize, 2), block.len);
    var saw_home = false;
    var saw_lang = false;
    for (block) |entry| {
        const line = std.mem.span(entry.?);
        if (std.mem.eql(u8, line, "HOME=/home/demo")) saw_home = true;
        if (std.mem.eql(u8, line, "LANG=C.UTF-8")) saw_lang = true;
    }
    try std.testing.expect(saw_home and saw_lang);
    try std.testing.expectEqual(@as(usize, 0), (try relaunchEnvironment(arena.allocator(), null)).len);
}

test "redirects resolve against the URL they answer" {
    var buffer: [feed.max_archive_url_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(
        "https://cdn.example.com/releases/Demo-1.1.0.AppImage",
        try resolveRedirect("https://example.com/download/latest", "https://cdn.example.com/releases/Demo-1.1.0.AppImage", &buffer),
    );
    try std.testing.expectEqualStrings(
        "https://example.com/releases/Demo-1.1.0.AppImage?sig=abc",
        try resolveRedirect("https://example.com/download/latest", "/releases/Demo-1.1.0.AppImage?sig=abc", &buffer),
    );
    try std.testing.expectEqualStrings(
        "https://example.com/download/Demo-1.1.0.AppImage",
        try resolveRedirect("https://example.com/download/latest", "Demo-1.1.0.AppImage", &buffer),
    );
    // A redirect away from HTTPS resolves, and the transfer then refuses it.
    const downgraded = try resolveRedirect("https://example.com/a", "http://example.com/b", &buffer);
    try std.testing.expect(!feed.urlAllowed(downgraded, .{}));
}

test "staged AppImage downgrade permission survives until install" {
    var tree = try TestTree.init();
    defer tree.deinit();
    const io = std.testing.io;
    const bytes = fakeAppImage(elf_machine, 'a');
    try tree.tmp.dir.writeFile(io, .{ .sub_path = "apps/Demo.AppImage", .data = &bytes });
    const found = tree.detectApp(alwaysWritable);
    var release: engine.Release = undefined;
    testRelease(&release, &bytes, "0.9.0");
    var source: BytesSource = .{ .bytes = &bytes };
    var progress: engine.Progress = .{};
    var buffer: [64]u8 = undefined;
    try stageFrom(io, &found, &release, .{}, &progress, source.source());
    try std.testing.expectError(error.NotStaged, apply(io, &found));
    try std.testing.expect(stagedVersionIn(io, &found, &buffer) == null);
    release.allow_downgrade = true;
    try stageFrom(io, &found, &release, .{}, &progress, source.source());
    try std.testing.expectEqualStrings("0.9.0", stagedVersionIn(io, &found, &buffer).?);
    try apply(io, &found);
    try std.testing.expectEqualStrings("1.0.0 0.9.0", takeLastUpdateIn(io, &found, &buffer).?);
}
