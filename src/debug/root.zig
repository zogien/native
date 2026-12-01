const std = @import("std");
const app_dirs = @import("app_dirs");
const trace = @import("trace");

pub const TraceMode = enum {
    off,
    events,
    runtime,
    all,

    pub fn includes(self: TraceMode, category: TraceMode) bool {
        return self == .all or self == category;
    }
};

pub const Config = struct {
    trace: TraceMode = .events,
    debug_overlay: bool = false,
};

pub const LogFormat = enum {
    text,
    json_lines,

    pub fn parse(value: []const u8) ?LogFormat {
        if (std.mem.eql(u8, value, "text")) return .text;
        if (std.mem.eql(u8, value, "jsonl") or std.mem.eql(u8, value, "json_lines")) return .json_lines;
        return null;
    }

    fn traceFormat(self: LogFormat) trace.Format {
        return switch (self) {
            .text => .text,
            .json_lines => .json_lines,
        };
    }
};

pub const LogPathBuffers = struct {
    log_dir: [1024]u8 = undefined,
    log_file: [1200]u8 = undefined,
    panic_file: [1200]u8 = undefined,
};

pub const LogPaths = struct {
    log_dir: []const u8,
    log_file: []const u8,
    panic_file: []const u8,
};

pub const LogSetup = struct {
    paths: LogPaths,
    format: LogFormat = .json_lines,
};

/// Records a sink drops after a failed open before trying again, so an
/// unwritable logs directory does not cost an open attempt per event.
const reopen_backoff_records: u32 = 64;

/// Appends trace records to a log file through one handle kept open
/// across records. Each record costs a stat of that handle and one
/// positional write at the end of the file. Reopening per record cost
/// about 6 ms per event on Windows, where opening and closing a file is
/// slow (real-time antivirus scanning included), and every dispatched
/// event writes a record under the default `events` trace.
///
/// Writing at the current length keeps the reopening sink's behavior when
/// two processes share the file, its race included: two records written
/// at the same moment can land at the same offset. A file deleted while
/// open (link count 0) is recreated at the path by the next record; a
/// file moved away keeps receiving records until the handle is reopened.
/// A failed write closes the handle and the next record reopens it; a
/// failed open drops records for a short backoff instead of retrying on
/// every event. The file is not size-capped. Thread-safe. Call `deinit` to
/// close the handle; otherwise it stays open until the process exits.
pub const FileTraceSink = struct {
    io: std.Io,
    log_dir: []const u8,
    path: []const u8,
    format: LogFormat = .json_lines,
    mutex: std.Io.Mutex = .init,
    file: ?std.Io.File = null,
    reopen_backoff: u32 = 0,

    pub fn init(io: std.Io, log_dir: []const u8, path: []const u8, format: LogFormat) FileTraceSink {
        return .{ .io = io, .log_dir = log_dir, .path = path, .format = format };
    }

    pub fn deinit(self: *FileTraceSink) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.closeFile();
    }

    pub fn sink(self: *FileTraceSink) trace.Sink {
        return .{ .context = self, .write_fn = write };
    }

    fn write(context: *anyopaque, record: trace.Record) trace.WriteError!void {
        const self: *FileTraceSink = @ptrCast(@alignCast(context));
        var line_buffer: [4096]u8 = undefined;
        const line = formatTraceLine(self.format, record, &line_buffer);
        if (line.len == 0) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.append(line);
    }

    fn append(self: *FileTraceSink, line: []const u8) void {
        var file = self.openFile() orelse return;
        var stat = file.stat(self.io) catch return self.closeFile();
        if (stat.nlink == 0) {
            self.closeFile();
            file = self.openFile() orelse return;
            stat = file.stat(self.io) catch return self.closeFile();
        }
        file.writePositionalAll(self.io, line, stat.size) catch self.closeFile();
    }

    fn openFile(self: *FileTraceSink) ?std.Io.File {
        if (self.file) |file| return file;
        if (self.reopen_backoff > 0) {
            self.reopen_backoff -= 1;
            return null;
        }
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(self.io, self.log_dir) catch {};
        const file = cwd.createFile(self.io, self.path, .{ .read = true, .truncate = false }) catch {
            self.reopen_backoff = reopen_backoff_records;
            return null;
        };
        self.file = file;
        return file;
    }

    fn closeFile(self: *FileTraceSink) void {
        if (self.file) |file| file.close(self.io);
        self.file = null;
    }
};

pub const FanoutTraceSink = struct {
    sinks: []const trace.Sink,

    pub fn sink(self: *FanoutTraceSink) trace.Sink {
        return .{ .context = self, .write_fn = write };
    }

    fn write(context: *anyopaque, record: trace.Record) trace.WriteError!void {
        const self: *FanoutTraceSink = @ptrCast(@alignCast(context));
        var first_error: ?trace.WriteError = null;
        for (self.sinks) |child| {
            child.write(record) catch |err| {
                if (first_error == null) first_error = err;
            };
        }
        if (first_error) |err| return err;
    }
};

pub fn setupLogging(io: std.Io, env_map: *std.process.Environ.Map, app_name: []const u8, buffers: *LogPathBuffers) !LogSetup {
    _ = io;
    const paths = try resolveLogPaths(buffers, app_name, envFromMap(env_map), env_map.get("NATIVE_SDK_LOG_DIR"));
    return .{
        .paths = paths,
        .format = if (env_map.get("NATIVE_SDK_LOG_FORMAT")) |value| LogFormat.parse(value) orelse .json_lines else .json_lines,
    };
}

/// Logging into the app's resolved logs directory (`AppData.logs`, null
/// when the platform convention could not resolve it). `NATIVE_SDK_LOG_DIR`
/// still wins over it, data-directory override or not.
pub fn setupLoggingIn(io: std.Io, env_map: *std.process.Environ.Map, logs_dir: ?[]const u8, buffers: *LogPathBuffers) !LogSetup {
    _ = io;
    const paths = try logPathsIn(buffers, env_map.get("NATIVE_SDK_LOG_DIR") orelse logs_dir orelse return error.MissingLogDir);
    return .{
        .paths = paths,
        .format = if (env_map.get("NATIVE_SDK_LOG_FORMAT")) |value| LogFormat.parse(value) orelse .json_lines else .json_lines,
    };
}

pub fn resolveLogPaths(buffers: *LogPathBuffers, app_name: []const u8, env: app_dirs.Env, override_dir: ?[]const u8) !LogPaths {
    if (override_dir) |dir| return logPathsIn(buffers, dir);
    var log_dir_buffer: [1024]u8 = undefined;
    return logPathsIn(buffers, try app_dirs.resolveOne(.{ .name = app_name }, app_dirs.currentPlatform(), env, .logs, &log_dir_buffer));
}

fn logPathsIn(buffers: *LogPathBuffers, dir: []const u8) !LogPaths {
    const platform = app_dirs.currentPlatform();
    const log_dir = try copyInto(&buffers.log_dir, dir);
    const log_file = try app_dirs.join(platform, &buffers.log_file, &.{ log_dir, "native-sdk.jsonl" });
    const panic_file = try app_dirs.join(platform, &buffers.panic_file, &.{ log_dir, "last-panic.txt" });
    return .{ .log_dir = log_dir, .log_file = log_file, .panic_file = panic_file };
}

pub fn installPanicCapture(io: std.Io, paths: LogPaths) void {
    panic_state.install(io, paths) catch {};
}

pub fn capturePanic(msg: []const u8, ra: ?usize) noreturn {
    panic_state.write(msg, ra) catch {};
    std.debug.defaultPanic(msg, ra);
}

pub fn parseTraceMode(value: []const u8) ?TraceMode {
    if (std.mem.eql(u8, value, "off")) return .off;
    if (std.mem.eql(u8, value, "events")) return .events;
    if (std.mem.eql(u8, value, "runtime")) return .runtime;
    if (std.mem.eql(u8, value, "all")) return .all;
    return null;
}

pub fn envFromMap(env_map: *std.process.Environ.Map) app_dirs.Env {
    return app_dirs.envFromMap(env_map);
}

/// One-off append that opens and closes the file — the panic path's
/// final record. Steady logging goes through `FileTraceSink`, which keeps
/// the file open.
pub fn appendTraceRecord(io: std.Io, log_dir: []const u8, path: []const u8, format: LogFormat, record: trace.Record) !void {
    var line_buffer: [4096]u8 = undefined;
    const line = formatTraceLine(format, record, &line_buffer);
    if (line.len == 0) return;
    try appendFile(io, log_dir, path, line);
}

/// Bounded formatting: oversized records are truncated (text) or
/// rewritten minimally (json), never turned into a write error that
/// would fail dispatch upstream.
fn formatTraceLine(format: LogFormat, record: trace.Record, line_buffer: *[4096]u8) []const u8 {
    return switch (format.traceFormat()) {
        .text => blk: {
            const text = trace.formatTextBounded(record, line_buffer[0 .. line_buffer.len - 1]);
            line_buffer[text.len] = '\n';
            break :blk line_buffer[0 .. text.len + 1];
        },
        .json_lines => trace.formatJsonLineBounded(record, line_buffer),
    };
}

fn appendFile(io: std.Io, directory: []const u8, path: []const u8, bytes: []const u8) !void {
    var cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, directory) catch {};
    var file = try cwd.createFile(io, path, .{ .read = true, .truncate = false });
    defer file.close(io);
    const stat = try file.stat(io);
    try file.writePositionalAll(io, bytes, stat.size);
}

fn copyInto(buffer: []u8, value: []const u8) ![]const u8 {
    if (value.len > buffer.len) return error.NoSpaceLeft;
    @memcpy(buffer[0..value.len], value);
    return buffer[0..value.len];
}

const PanicState = struct {
    installed: bool = false,
    io: std.Io = undefined,
    log_dir_buffer: [1024]u8 = undefined,
    log_file_buffer: [1200]u8 = undefined,
    panic_file_buffer: [1200]u8 = undefined,
    log_dir: []const u8 = &.{},
    log_file: []const u8 = &.{},
    panic_file: []const u8 = &.{},

    fn install(self: *PanicState, io: std.Io, paths: LogPaths) !void {
        self.io = io;
        self.log_dir = try copyInto(&self.log_dir_buffer, paths.log_dir);
        self.log_file = try copyInto(&self.log_file_buffer, paths.log_file);
        self.panic_file = try copyInto(&self.panic_file_buffer, paths.panic_file);
        self.installed = true;
    }

    fn write(self: *PanicState, msg: []const u8, ra: ?usize) !void {
        if (!self.installed) return;
        var report_buffer: [1024]u8 = undefined;
        var report = std.Io.Writer.fixed(&report_buffer);
        try report.print("panic: {s}\n", .{msg});
        if (ra) |addr| try report.print("return_address: 0x{x}\n", .{addr});

        var cwd = std.Io.Dir.cwd();
        cwd.createDirPath(self.io, self.log_dir) catch {};
        try cwd.writeFile(self.io, .{ .sub_path = self.panic_file, .data = report.buffered() });

        var fields: [1]trace.Field = undefined;
        const field_slice = if (ra) |addr| blk: {
            fields[0] = trace.uint("return_address", addr);
            break :blk fields[0..1];
        } else fields[0..0];
        try appendTraceRecord(self.io, self.log_dir, self.log_file, .json_lines, trace.event(.{}, .fatal, "panic", msg, field_slice));
    }
};

var panic_state: PanicState = .{};

test "trace mode parsing and matching" {
    try std.testing.expectEqual(TraceMode.events, parseTraceMode("events").?);
    try std.testing.expect(TraceMode.all.includes(.runtime));
    try std.testing.expect(!TraceMode.events.includes(.runtime));
}

test "log path resolution uses platform logs directory and overrides" {
    var buffers: LogPathBuffers = .{};
    const env: app_dirs.Env = .{ .home = "/Users/alice", .tmpdir = "/tmp" };
    const paths = try resolveLogPaths(&buffers, "dev.native_sdk.test", env, "/tmp/native-sdk-logs");
    try std.testing.expectEqualStrings("/tmp/native-sdk-logs", paths.log_dir);
    try std.testing.expect(std.mem.indexOf(u8, paths.log_file, "native-sdk.jsonl") != null);
    try std.testing.expect(std.mem.indexOf(u8, paths.panic_file, "last-panic.txt") != null);
}

test "log setup uses the resolved logs directory unless NATIVE_SDK_LOG_DIR overrides it" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var buffers: LogPathBuffers = .{};
    const sep = std.fs.path.sep_str;
    const resolved = try setupLoggingIn(std.testing.io, &env, "root" ++ sep ++ "logs", &buffers);
    try std.testing.expectEqualStrings("root" ++ sep ++ "logs", resolved.paths.log_dir);
    try std.testing.expectEqualStrings("root" ++ sep ++ "logs" ++ sep ++ "native-sdk.jsonl", resolved.paths.log_file);
    try std.testing.expectEqualStrings("root" ++ sep ++ "logs" ++ sep ++ "last-panic.txt", resolved.paths.panic_file);
    try std.testing.expectError(error.MissingLogDir, setupLoggingIn(std.testing.io, &env, null, &buffers));
    try env.put("NATIVE_SDK_LOG_DIR", "elsewhere");
    try std.testing.expectEqualStrings("elsewhere", (try setupLoggingIn(std.testing.io, &env, "root" ++ sep ++ "logs", &buffers)).paths.log_dir);
    try std.testing.expectEqualStrings("elsewhere", (try setupLoggingIn(std.testing.io, &env, null, &buffers)).paths.log_dir);
}

fn testRecord(index: u64) trace.Record {
    return trace.event(.{ .ns = index }, .info, "runtime.event", null, &.{});
}

fn readTestFile(dir: std.Io.Dir, sub_path: []const u8, buffer: []u8) ![]const u8 {
    return dir.readFile(std.testing.io, sub_path, buffer);
}

fn countLines(bytes: []const u8) usize {
    return std.mem.count(u8, bytes, "\n");
}

test "file trace sink appends every record through one kept handle" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [256]u8 = undefined;
    var file_buffer: [256]u8 = undefined;
    const log_dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}/logs", .{tmp.sub_path[0..]});
    const log_file = try std.fmt.bufPrint(&file_buffer, "{s}/native-sdk.jsonl", .{log_dir});

    var file_sink = FileTraceSink.init(std.testing.io, log_dir, log_file, .json_lines);
    defer file_sink.deinit();
    const sink = file_sink.sink();
    try sink.write(testRecord(1));
    // Move the file away: records that follow still land in it, so the
    // sink is writing through the handle it opened, not reopening the path.
    try tmp.dir.rename("logs/native-sdk.jsonl", tmp.dir, "logs/moved.jsonl", std.testing.io);
    try sink.write(testRecord(2));
    try sink.write(testRecord(3));

    var read_buffer: [4096]u8 = undefined;
    const bytes = try readTestFile(tmp.dir, "logs/moved.jsonl", &read_buffer);
    try std.testing.expectEqual(@as(usize, 3), countLines(bytes));
    const first = std.mem.indexOf(u8, bytes, "\"timestamp_ns\":1").?;
    const third = std.mem.indexOf(u8, bytes, "\"timestamp_ns\":3").?;
    try std.testing.expect(first < third);
    try std.testing.expectError(error.FileNotFound, readTestFile(tmp.dir, "logs/native-sdk.jsonl", &read_buffer));

    // A closed handle is reopened at the path by the next record.
    file_sink.deinit();
    try std.testing.expect(file_sink.file == null);
    try sink.write(testRecord(4));
    try std.testing.expectEqual(@as(usize, 1), countLines(try readTestFile(tmp.dir, "logs/native-sdk.jsonl", &read_buffer)));
}

test "file trace sink recreates a log file deleted while open" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [256]u8 = undefined;
    var file_buffer: [256]u8 = undefined;
    const log_dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const log_file = try std.fmt.bufPrint(&file_buffer, "{s}/native-sdk.jsonl", .{log_dir});

    var file_sink = FileTraceSink.init(std.testing.io, log_dir, log_file, .json_lines);
    defer file_sink.deinit();
    const sink = file_sink.sink();
    try sink.write(testRecord(1));
    try tmp.dir.deleteFile(std.testing.io, "native-sdk.jsonl");
    try sink.write(testRecord(2));
    var read_buffer: [4096]u8 = undefined;
    const bytes = try readTestFile(tmp.dir, "native-sdk.jsonl", &read_buffer);
    try std.testing.expectEqual(@as(usize, 1), countLines(bytes));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"timestamp_ns\":2") != null);
}

test "two sinks sharing one log file append after each other's records" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [256]u8 = undefined;
    var file_buffer: [256]u8 = undefined;
    const log_dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const log_file = try std.fmt.bufPrint(&file_buffer, "{s}/native-sdk.jsonl", .{log_dir});

    // Two sinks with their own kept handles, as two app processes have.
    var first = FileTraceSink.init(std.testing.io, log_dir, log_file, .json_lines);
    defer first.deinit();
    var second = FileTraceSink.init(std.testing.io, log_dir, log_file, .json_lines);
    defer second.deinit();
    for (1..7) |index| try (if (index % 2 == 1) first.sink() else second.sink()).write(testRecord(index));

    var read_buffer: [4096]u8 = undefined;
    const bytes = try readTestFile(tmp.dir, "native-sdk.jsonl", &read_buffer);
    try std.testing.expectEqual(@as(usize, 6), countLines(bytes));
    var previous: usize = 0;
    for (1..7) |index| {
        var needle_buffer: [32]u8 = undefined;
        const needle = try std.fmt.bufPrint(&needle_buffer, "\"timestamp_ns\":{d},", .{index});
        const at = std.mem.indexOf(u8, bytes, needle).?;
        try std.testing.expect(index == 1 or at > previous);
        previous = at;
    }
}

test "file trace sink backs off after a failed open and recovers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A regular file where the logs directory should be makes every open fail.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "logs", .data = "" });
    var dir_buffer: [256]u8 = undefined;
    var file_buffer: [256]u8 = undefined;
    const log_dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}/logs", .{tmp.sub_path[0..]});
    const log_file = try std.fmt.bufPrint(&file_buffer, "{s}/native-sdk.jsonl", .{log_dir});

    var file_sink = FileTraceSink.init(std.testing.io, log_dir, log_file, .json_lines);
    defer file_sink.deinit();
    const sink = file_sink.sink();
    try sink.write(testRecord(1));
    try std.testing.expect(file_sink.file == null);
    try std.testing.expectEqual(reopen_backoff_records, file_sink.reopen_backoff);

    // The directory becomes writable, but records inside the backoff are dropped.
    try tmp.dir.deleteFile(std.testing.io, "logs");
    for (0..reopen_backoff_records) |index| try sink.write(testRecord(2 + index));
    try std.testing.expect(file_sink.file == null);
    try sink.write(testRecord(1000));
    var read_buffer: [4096]u8 = undefined;
    const bytes = try readTestFile(tmp.dir, "logs/native-sdk.jsonl", &read_buffer);
    try std.testing.expectEqual(@as(usize, 1), countLines(bytes));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"timestamp_ns\":1000") != null);
}

test "fanout sink writes every child sink" {
    var records_a: [2]trace.Record = undefined;
    var records_b: [2]trace.Record = undefined;
    var sink_a = trace.BufferSink.init(&records_a);
    var sink_b = trace.BufferSink.init(&records_b);
    const sinks = [_]trace.Sink{ sink_a.sink(), sink_b.sink() };
    var fanout: FanoutTraceSink = .{ .sinks = &sinks };

    try fanout.sink().write(trace.event(.{ .ns = 1 }, .info, "one", null, &.{}));

    try std.testing.expectEqual(@as(usize, 1), sink_a.written().len);
    try std.testing.expectEqual(@as(usize, 1), sink_b.written().len);
}
