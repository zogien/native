//! Moving an installed version out of the way before the installer
//! replaces it or the uninstaller removes it, the way electron-builder's
//! `atomicRMDir` does:
//!
//!   <root>\.native-old\<n>\   where the old version goes, on the same
//!                              volume, so every move is a rename
//!
//! Windows renames an executable that runs and a file another program
//! maps, but deletes neither. So the old version moves aside first and is
//! deleted from there afterwards, as far as it can be. A file that cannot
//! move (a program holds it open without sharing delete) stops the whole
//! step: everything moved before it goes back, and the installed version
//! stays as it was. What could not be deleted stays under `.native-old`,
//! which no check reads; the next installation clears it, and an
//! uninstallation schedules it for the next sign-in.
//!
//! Every function here works on any host; the Win32 parts (the move
//! itself, Restart Manager) are in main.zig.

const std = @import("std");
const Io = std.Io;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;

/// Under the install root.
pub const staging = ".native-old";

/// Renames `from` to `to` (absolute paths on one volume) without
/// replacing anything at `to`; false when it cannot.
pub const Mover = struct {
    context: ?*anyopaque = null,
    move: *const fn (context: ?*anyopaque, from: []const u8, to: []const u8) bool,

    fn run(mover: Mover, from: []const u8, to: []const u8) bool {
        return mover.move(mover.context, from, to);
    }
};

pub const Result = union(enum) {
    /// Every entry that existed is under `staged` (absolute), and the
    /// directories its files left behind are gone where they could go.
    moved: []const u8,
    /// `path` (relative to the root) could not move. Everything moved
    /// before it is back in place unless `restored` is false.
    blocked: struct { path: []const u8, restored: bool },
};

const Move = struct { from: []const u8, to: []const u8 };

/// Moves each of `entries` (names directly under `root_path`) that exists
/// into a new `.native-old\<n>`: a whole directory when it can, else file
/// by file, which also gets past a program whose working directory is
/// inside it. All or nothing: the first entry or file that cannot move,
/// or any error on the way, returns everything already moved. Fails
/// without moving anything only when it cannot make the staging folder.
/// `arena` keeps what it allocates.
pub fn setAside(arena: Allocator, io: Io, root_path: []const u8, entries: []const []const u8, mover: Mover) !Result {
    var root = try Dir.cwd().openDir(io, root_path, .{ .iterate = true });
    defer root.close(io);
    const kinds = try entryKinds(arena, io, root, entries);
    const staged = try std.fs.path.join(arena, &.{ root_path, try createStaging(arena, io, root) });

    var moves: std.ArrayList(Move) = .empty;
    // Directories that file-by-file moves emptied, parents first.
    var emptied: std.ArrayList([]const u8) = .empty;
    var current: []const u8 = "";
    const blocked = moveAll(arena, io, root, root_path, staged, entries, kinds, mover, &moves, &emptied, &current) catch current;
    if (blocked) |path| return rollback(io, staged, moves.items, mover, path);
    var index = emptied.items.len;
    while (index > 0) {
        index -= 1;
        root.deleteDir(io, emptied.items[index]) catch {};
    }
    return .{ .moved = staged };
}

/// The moves of `setAside`. Answers what could not move, or null; on an
/// error, `current` names the entry it stopped at.
fn moveAll(
    arena: Allocator,
    io: Io,
    root: Dir,
    root_path: []const u8,
    staged: []const u8,
    entries: []const []const u8,
    kinds: []const ?std.Io.File.Kind,
    mover: Mover,
    moves: *std.ArrayList(Move),
    emptied: *std.ArrayList([]const u8),
    current: *[]const u8,
) !?[]const u8 {
    for (entries, kinds) |name, found| {
        const kind = found orelse continue;
        current.* = name;
        const from = try std.fs.path.join(arena, &.{ root_path, name });
        const to = try std.fs.path.join(arena, &.{ staged, name });
        if (mover.run(from, to)) {
            try moves.append(arena, .{ .from = from, .to = to });
            continue;
        }
        if (kind != .directory) return name;
        if (try moveEach(arena, io, root, from, to, name, mover, moves, emptied)) |path| return path;
    }
    return null;
}

/// The kind of each of `names` in `dir` as its listing gives them, null
/// for a name not there. A listing opens none of them: opening a file a
/// program holds without sharing reads waits seconds before it fails.
pub fn entryKinds(arena: Allocator, io: Io, dir: Dir, names: []const []const u8) ![]?std.Io.File.Kind {
    const kinds = try arena.alloc(?std.Io.File.Kind, names.len);
    @memset(kinds, null);
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        for (names, kinds) |name, *kind| {
            // Windows compares names without case; the installer writes
            // these in ASCII.
            if (std.ascii.eqlIgnoreCase(entry.name, name)) kind.* = entry.kind;
        }
    }
    return kinds;
}

/// Moves the files of directory `name` one by one into `to`, creating its
/// directories there. Answers the relative path of the first file that
/// could not move, or null.
fn moveEach(
    arena: Allocator,
    io: Io,
    root: Dir,
    from: []const u8,
    to: []const u8,
    name: []const u8,
    mover: Mover,
    moves: *std.ArrayList(Move),
    emptied: *std.ArrayList([]const u8),
) !?[]const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    var files: std.ArrayList([]const u8) = .empty;
    {
        var dir = try root.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(io);
        var walker = try dir.walk(arena);
        defer walker.deinit();
        // Listed in full first: the moves change the directories walked.
        while (try walker.next(io)) |entry| {
            const path = try arena.dupe(u8, entry.path);
            // A link moves as itself; the walk does not enter it.
            try (if (entry.kind == .directory) &dirs else &files).append(arena, path);
        }
    }
    try Dir.cwd().createDir(io, to, .default_dir);
    try emptied.append(arena, name);
    for (dirs.items) |path| {
        try Dir.cwd().createDir(io, try std.fs.path.join(arena, &.{ to, path }), .default_dir);
        try emptied.append(arena, try std.fs.path.join(arena, &.{ name, path }));
    }
    for (files.items) |path| {
        const source = try std.fs.path.join(arena, &.{ from, path });
        const target = try std.fs.path.join(arena, &.{ to, path });
        if (!mover.run(source, target)) return try std.fs.path.join(arena, &.{ name, path });
        try moves.append(arena, .{ .from = source, .to = target });
    }
    return null;
}

/// Moves everything back, newest first, and removes the staging folder
/// when nothing is left in it.
fn rollback(io: Io, staged: []const u8, moves: []const Move, mover: Mover, blocked: []const u8) Result {
    var restored = true;
    var index = moves.len;
    while (index > 0) {
        index -= 1;
        if (!mover.run(moves[index].to, moves[index].from)) restored = false;
    }
    // Only empty directories remain unless a move back failed; then the
    // staged files are the only copy and stay. The folder stays as it
    // was, without an empty .native-old.
    if (restored and deleteTree(io, staged)) {
        if (std.fs.path.dirname(staged)) |parent| Dir.cwd().deleteDir(io, parent) catch {};
    }
    return .{ .blocked = .{ .path = blocked, .restored = restored } };
}

/// `.native-old\<n>` for the lowest free `n`, relative to the root.
fn createStaging(arena: Allocator, io: Io, root: Dir) ![]const u8 {
    const stat: ?Dir.Stat = root.statFile(io, staging, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (stat) |found| {
        // Anything but a directory the installer made, a link above all,
        // is left alone.
        if (found.kind != .directory) return error.StagingNotADirectory;
    } else try root.createDir(io, staging, .default_dir);
    var number: u32 = 1;
    while (number <= 10_000) : (number += 1) {
        const path = try std.fmt.allocPrint(arena, "{s}{c}{d}", .{ staging, std.fs.path.sep, number });
        root.createDir(io, path, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        return path;
    }
    return error.NoStagingName;
}

/// Deletes what it can of `.native-old` under `root_path`: whatever an
/// earlier installation or uninstallation could not. True when nothing of
/// it is left.
pub fn clearStaging(io: Io, root_path: []const u8) bool {
    var root = Dir.cwd().openDir(io, root_path, .{}) catch |err| return err == error.FileNotFound;
    defer root.close(io);
    const stat = root.statFile(io, staging, .{ .follow_symlinks = false }) catch |err| return err == error.FileNotFound;
    if (stat.kind != .directory) return false;
    var cleared = true;
    {
        var dir = root.openDir(io, staging, .{ .iterate = true, .follow_symlinks = false }) catch return false;
        defer dir.close(io);
        var iterator = dir.iterate();
        while (iterator.next(io) catch return false) |entry| {
            if (!deleteEntry(io, dir, entry.name, entry.kind)) cleared = false;
        }
    }
    root.deleteDir(io, staging) catch return false;
    return cleared;
}

/// Deletes the tree at `path` (absolute) as far as it can, never following
/// a link out of it. True when it is gone.
pub fn deleteTree(io: Io, path: []const u8) bool {
    const parent_path = std.fs.path.dirname(path) orelse return false;
    var parent = Dir.cwd().openDir(io, parent_path, .{}) catch return false;
    defer parent.close(io);
    const name = std.fs.path.basename(path);
    const stat = parent.statFile(io, name, .{ .follow_symlinks = false }) catch |err| return err == error.FileNotFound;
    return deleteEntry(io, parent, name, stat.kind);
}

fn deleteEntry(io: Io, parent: Dir, name: []const u8, kind: std.Io.File.Kind) bool {
    if (kind != .directory) {
        // A link to a directory is removed as a directory, never followed.
        parent.deleteFile(io, name) catch parent.deleteDir(io, name) catch return false;
        return true;
    }
    var gone = true;
    {
        var dir = parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch return false;
        defer dir.close(io);
        var iterator = dir.iterate();
        while (iterator.next(io) catch return false) |entry| {
            if (!deleteEntry(io, dir, entry.name, entry.kind)) gone = false;
        }
    }
    parent.deleteDir(io, name) catch return false;
    return gone;
}

/// The directories under `entries` of `root_path` that are still there,
/// deepest first, relative to the root: what an uninstallation left
/// because a program's working directory was in it. Removes the empty
/// ones it can first.
pub fn leftoverDirectories(arena: Allocator, io: Io, root_path: []const u8, entries: []const []const u8) ![]const []const u8 {
    var root = try Dir.cwd().openDir(io, root_path, .{});
    defer root.close(io);
    var left: std.ArrayList([]const u8) = .empty;
    for (entries) |name| {
        const stat = root.statFile(io, name, .{ .follow_symlinks = false }) catch continue;
        if (stat.kind != .directory) continue;
        var dirs: std.ArrayList([]const u8) = .empty;
        try dirs.append(arena, name);
        {
            var dir = root.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
            defer dir.close(io);
            var walker = try dir.walk(arena);
            defer walker.deinit();
            while (walker.next(io) catch null) |entry| {
                if (entry.kind == .directory) try dirs.append(arena, try std.fs.path.join(arena, &.{ name, entry.path }));
            }
        }
        var index = dirs.items.len;
        while (index > 0) {
            index -= 1;
            root.deleteDir(io, dirs.items[index]) catch try left.append(arena, dirs.items[index]);
        }
    }
    return left.toOwnedSlice(arena);
}

/// The names of the programs Restart Manager found using the files, as the
/// installer lists them: one per line, each once, at most `max_listed`,
/// each cut to `max_name` bytes, so the message fits an NSIS string.
pub fn formatHolders(arena: Allocator, names: []const []const u8) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    var omitted = false;
    for (names) |raw| {
        const name = std.mem.trim(u8, raw, " \t\r\n");
        if (name.len == 0) continue;
        const shown = truncateUtf8(name, max_name);
        for (seen.items) |earlier| {
            if (std.ascii.eqlIgnoreCase(earlier, shown)) break;
        } else {
            if (seen.items.len == max_listed) {
                omitted = true;
                continue;
            }
            try seen.append(arena, shown);
            try text.appendSlice(arena, "    ");
            for (shown) |byte| try text.append(arena, if (byte < 0x20) ' ' else byte);
            try text.appendSlice(arena, "\r\n");
        }
    }
    if (omitted) try text.appendSlice(arena, "    ...\r\n");
    return text.toOwnedSlice(arena);
}

pub const max_listed = 8;
pub const max_name = 64;

fn truncateUtf8(text: []const u8, limit: usize) []const u8 {
    if (text.len <= limit) return text;
    var end = limit;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// Windows runs a RunOnce command line of at most 260 characters.
pub const max_run_once = 260;

/// The command a RunOnce entry runs at the next sign-in to remove what an
/// uninstallation left: `.native-old` with everything in it, then the
/// leftover directories (`dirs`, deepest first) and the install folder
/// only while they are empty, so a reinstallation in the meantime loses
/// nothing. Null when it cannot be written within the limit, or the root
/// holds a character cmd.exe would expand inside quotes.
pub fn cleanupCommand(arena: Allocator, cmd_exe: []const u8, root_path: []const u8, dirs: []const []const u8) !?[]const u8 {
    const leaf = std.fs.path.basenameWindows(root_path);
    if (leaf.len == 0 or leaf.len == root_path.len) return null;
    for ([_][]const u8{ cmd_exe, root_path }) |text| {
        if (std.mem.indexOfAny(u8, text, "%\"\r\n") != null) return null;
    }
    var kept = dirs.len;
    while (true) : (kept -= 1) {
        var command: std.ArrayList(u8) = .empty;
        try command.print(arena, "\"{s}\" /d /c cd /d \"{s}\" && (rd /s /q {s}", .{ cmd_exe, root_path, staging });
        for (dirs[0..kept]) |dir| {
            // A folder name from the image could hold %...% as well.
            if (std.mem.indexOfAny(u8, dir, "%\"\r\n") != null) continue;
            try command.print(arena, " & rd \"{s}\"", .{dir});
        }
        try command.print(arena, " & cd .. & rd \"{s}\")", .{leaf});
        if (try std.unicode.calcWtf16LeLen(command.items) <= max_run_once) return command.items;
        if (kept == 0) return null;
    }
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

/// Renames like the Win32 move, refusing the paths in `refuse`.
pub const TestMover = struct {
    io: Io,
    refuse: []const []const u8 = &.{},
    /// Refuses whole directories, as a working directory inside them does.
    refuse_directories: bool = false,
    /// Refuses these, by suffix, only on the way back out of staging.
    refuse_back: []const []const u8 = &.{},
    /// Puts a file where the refused directory with this suffix would go,
    /// so staging its files fails with an error rather than a refusal.
    obstruct: ?[]const u8 = null,
    calls: usize = 0,

    pub fn mover(self: *TestMover) Mover {
        return .{ .context = self, .move = moveFn };
    }

    fn moveFn(context: ?*anyopaque, from: []const u8, to: []const u8) bool {
        const self: *TestMover = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        for (self.refuse) |suffix| if (std.mem.endsWith(u8, from, suffix)) return false;
        if (std.mem.indexOf(u8, from, staging) != null) {
            for (self.refuse_back) |suffix| if (std.mem.endsWith(u8, from, suffix)) return false;
        }
        if (self.refuse_directories) {
            const stat = Dir.cwd().statFile(self.io, from, .{ .follow_symlinks = false }) catch return false;
            if (stat.kind == .directory) {
                if (self.obstruct) |suffix| if (std.mem.endsWith(u8, from, suffix)) {
                    Dir.cwd().writeFile(self.io, .{ .sub_path = to, .data = "in the way" }) catch {};
                };
                return false;
            }
        }
        Dir.cwd().access(self.io, to, .{}) catch {
            Dir.rename(Dir.cwd(), from, Dir.cwd(), to, self.io) catch return false;
            return true;
        };
        return false;
    }
};

const Fixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,

    fn init() !Fixture {
        var fixture: Fixture = .{ .tmp = testing.tmpDir(.{}), .arena_state = .init(testing.allocator), .root = undefined };
        errdefer fixture.deinit();
        const io = testing.io;
        for ([_][]const u8{ "app/bin", "app/resources/assets", "app/resources/empty", "app.prev/bin" }) |path| try fixture.tmp.dir.createDirPath(io, path);
        for ([_][]const u8{ "app/native-install.json", "app/bin/notes.exe", "app/resources/assets/icon.png", "app.prev/bin/notes.exe", "notes.exe", "keep.txt" }) |path| {
            try fixture.tmp.dir.writeFile(io, .{ .sub_path = path, .data = path });
        }
        fixture.root = try fixture.tmp.dir.realPathFileAlloc(io, ".", fixture.arena_state.allocator());
        return fixture;
    }

    fn deinit(fixture: *Fixture) void {
        fixture.arena_state.deinit();
        fixture.tmp.cleanup();
    }

    fn arena(fixture: *Fixture) Allocator {
        return fixture.arena_state.allocator();
    }

    fn exists(fixture: *Fixture, path: []const u8) bool {
        fixture.tmp.dir.access(testing.io, path, .{}) catch return false;
        return true;
    }

    fn expectFile(fixture: *Fixture, path: []const u8) !void {
        try fixture.expectMoved(path, path);
    }

    /// Each file holds its original path, so a file put back in the wrong
    /// place shows.
    fn expectMoved(fixture: *Fixture, path: []const u8, original: []const u8) !void {
        const bytes = try fixture.tmp.dir.readFileAlloc(testing.io, path, testing.allocator, .limited(4096));
        defer testing.allocator.free(bytes);
        try testing.expectEqualStrings(original, bytes);
    }

    fn expectInstalled(fixture: *Fixture) !void {
        for ([_][]const u8{ "app/native-install.json", "app/bin/notes.exe", "app/resources/assets/icon.png", "app.prev/bin/notes.exe", "notes.exe", "keep.txt" }) |path| try fixture.expectFile(path);
        try testing.expect(fixture.exists("app/resources/empty"));
    }
};

const test_entries = [_][]const u8{ "app.next", "app.prev", "app", "notes.exe", "notes.exe.old" };

test "the installed version moves aside whole and leaves everything else" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var mover: TestMover = .{ .io = testing.io };
    const result = try setAside(fixture.arena(), testing.io, fixture.root, &test_entries, mover.mover());
    const staged = result.moved;
    try testing.expectEqualStrings(try std.fs.path.join(fixture.arena(), &.{ fixture.root, staging, "1" }), staged);
    // One rename for each entry that exists.
    try testing.expectEqual(@as(usize, 3), mover.calls);
    for ([_][]const u8{ "app", "app.prev", "notes.exe" }) |name| try testing.expect(!fixture.exists(name));
    try fixture.expectFile("keep.txt");
    try fixture.expectMoved(".native-old/1/app/bin/notes.exe", "app/bin/notes.exe");
    try fixture.expectMoved(".native-old/1/notes.exe", "notes.exe");
    try testing.expect(deleteTree(testing.io, staged));
    try testing.expect(clearStaging(testing.io, fixture.root));
    try testing.expect(!fixture.exists(staging));
}

test "a directory that cannot move whole moves file by file and leaves no files behind" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var mover: TestMover = .{ .io = testing.io, .refuse_directories = true };
    const staged = (try setAside(fixture.arena(), testing.io, fixture.root, &test_entries, mover.mover())).moved;
    try fixture.expectMoved(".native-old/1/app/bin/notes.exe", "app/bin/notes.exe");
    try fixture.expectMoved(".native-old/1/app/resources/assets/icon.png", "app/resources/assets/icon.png");
    try fixture.expectMoved(".native-old/1/app.prev/bin/notes.exe", "app.prev/bin/notes.exe");
    try testing.expect(fixture.exists(".native-old/1/app/resources/empty"));
    // The emptied directories went once every file had moved.
    try testing.expect(!fixture.exists("app"));
    try testing.expect(!fixture.exists("app.prev"));
    _ = staged;
}

test "a file that cannot move puts everything back where it was" {
    for ([_][]const u8{ "icon.png", "notes.exe", "native-install.json" }) |blocked| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        var mover: TestMover = .{ .io = testing.io, .refuse_directories = true, .refuse = &.{blocked} };
        const result = try setAside(fixture.arena(), testing.io, fixture.root, &test_entries, mover.mover());
        try testing.expect(result.blocked.restored);
        try testing.expect(std.mem.endsWith(u8, result.blocked.path, blocked));
        try fixture.expectInstalled();
        // Nothing staged is left, not even an empty .native-old.
        try testing.expect(!fixture.exists(staging));
    }
}

test "the launcher that cannot move brings the moved directories back" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // app.prev and app move whole; the launcher after them does not.
    var mover: TestMover = .{ .io = testing.io, .refuse = &.{"notes.exe"} };
    const result = try setAside(fixture.arena(), testing.io, fixture.root, &test_entries, mover.mover());
    try testing.expectEqualStrings("notes.exe", result.blocked.path);
    try fixture.expectInstalled();
}

test "an error partway through puts back everything moved before it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // app.prev moves file by file; staging app\ then fails with an error.
    var mover: TestMover = .{ .io = testing.io, .refuse_directories = true, .obstruct = std.fs.path.sep_str ++ "app" };
    const result = try setAside(fixture.arena(), testing.io, fixture.root, &test_entries, mover.mover());
    try testing.expectEqualStrings("app", result.blocked.path);
    try testing.expect(result.blocked.restored);
    try fixture.expectInstalled();
}

test "a file that cannot move back keeps its staged copy and says so" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var mover: TestMover = .{ .io = testing.io, .refuse = &.{"notes.exe"}, .refuse_back = &.{"app.prev"} };
    const result = try setAside(fixture.arena(), testing.io, fixture.root, &test_entries, mover.mover());
    try testing.expect(!result.blocked.restored);
    // app went back; app.prev is only in staging, and staging stays.
    try fixture.expectFile("app/bin/notes.exe");
    try testing.expect(!fixture.exists("app.prev"));
    try fixture.expectMoved(".native-old/1/app.prev/bin/notes.exe", "app.prev/bin/notes.exe");
}

test "each attempt stages under a fresh name and clearing removes what it can" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    try fixture.tmp.dir.createDirPath(io, ".native-old/1/app/bin");
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = ".native-old/1/app/bin/old.exe", .data = "old" });
    var mover: TestMover = .{ .io = io };
    const staged = (try setAside(fixture.arena(), io, fixture.root, &.{"app"}, mover.mover())).moved;
    try testing.expect(std.mem.endsWith(u8, staged, "2"));
    try testing.expect(clearStaging(io, fixture.root));
    try testing.expect(!fixture.exists(staging));
    try fixture.expectFile("keep.txt");
}

test "a staging entry that is not a directory is never used or followed" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = staging, .data = "a file" });
    var mover: TestMover = .{ .io = io };
    try testing.expectError(error.StagingNotADirectory, setAside(fixture.arena(), io, fixture.root, &test_entries, mover.mover()));
    try fixture.expectInstalled();
    try testing.expect(!clearStaging(io, fixture.root));
}

test "deleting a staged tree removes a link without touching its target" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    try fixture.tmp.dir.createDirPath(io, ".native-old/1");
    try fixture.tmp.dir.symLink(io, "../../app", ".native-old/1/link", .{ .is_directory = true });
    try testing.expect(clearStaging(io, fixture.root));
    try fixture.expectInstalled();
}

test "leftover directories are listed deepest first after the empty ones go" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    try fixture.tmp.dir.deleteTree(io, "app");
    try fixture.tmp.dir.createDirPath(io, "app/bin/sub");
    try fixture.tmp.dir.createDirPath(io, "app/empty");
    // A file keeps app\bin and app, as a working directory would.
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "app/bin/held", .data = "x" });
    const left = try leftoverDirectories(fixture.arena(), io, fixture.root, &.{ "app.next", "app" });
    try testing.expectEqual(@as(usize, 2), left.len);
    try testing.expectEqualStrings(try std.fs.path.join(fixture.arena(), &.{ "app", "bin" }), left[0]);
    try testing.expectEqualStrings("app", left[1]);
    try testing.expect(!fixture.exists("app/empty"));
    try testing.expect(!fixture.exists("app/bin/sub"));
}

test "programs using the files are listed once each, within bounds" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("", try formatHolders(arena, &.{ "", "  " }));
    try testing.expectEqualStrings("    Notepad\r\n    Acme Notes\r\n", try formatHolders(arena, &.{ "Notepad", "Acme Notes", "notepad", " Notepad\n" }));
    var many: [12][]const u8 = undefined;
    for (&many, 0..) |*name, index| name.* = try std.fmt.allocPrint(arena, "Program {d}", .{index});
    const text = try formatHolders(arena, &many);
    try testing.expectEqual(@as(usize, max_listed + 1), std.mem.count(u8, text, "\r\n"));
    try testing.expect(std.mem.endsWith(u8, text, "    ...\r\n"));
    // A long name is cut on a character boundary.
    const long = "名" ** 30;
    const cut = try formatHolders(arena, &.{long});
    try testing.expectEqual(@as(usize, 4 + 63 + 2), cut.len);
    try testing.expect(std.unicode.utf8ValidateSlice(cut));
}

test "the sign-in cleanup removes staging, then only empty folders, within the limit" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cmd = "C:\\Windows\\system32\\cmd.exe";
    const root = "C:\\Users\\Me\\AppData\\Local\\Programs\\Acme Notes";
    try testing.expectEqualStrings(
        "\"C:\\Windows\\system32\\cmd.exe\" /d /c cd /d \"C:\\Users\\Me\\AppData\\Local\\Programs\\Acme Notes\" && (rd /s /q .native-old & rd \"app\\bin\" & rd \"app\" & cd .. & rd \"Acme Notes\")",
        (try cleanupCommand(arena, cmd, root, &.{ "app\\bin", "app" })).?,
    );
    try testing.expectEqualStrings(
        "\"C:\\Windows\\system32\\cmd.exe\" /d /c cd /d \"C:\\Users\\Me\\AppData\\Local\\Programs\\Acme Notes\" && (rd /s /q .native-old & cd .. & rd \"Acme Notes\")",
        (try cleanupCommand(arena, cmd, root, &.{})).?,
    );
    // Directories that do not fit are left out, deepest kept first.
    const deep = "C:\\Users\\Me\\AppData\\Local\\Programs\\" ++ "x" ** 40;
    const fitted = (try cleanupCommand(arena, cmd, deep, &.{ "app\\resources\\assets\\fonts", "app\\resources\\assets", "app\\resources", "app" })).?;
    try testing.expect(fitted.len <= max_run_once);
    try testing.expect(std.mem.indexOf(u8, fitted, "rd \"app\\resources\\assets\\fonts\"") != null);
    try testing.expect(std.mem.indexOf(u8, fitted, "rd \"app\")") == null);
    try testing.expect(try cleanupCommand(arena, cmd, "C:\\" ++ "y" ** 250, &.{}) == null);
    // cmd.exe expands %...% even inside quotes.
    try testing.expect(try cleanupCommand(arena, cmd, "C:\\Apps\\100%done%", &.{}) == null);
    try testing.expectEqualStrings(
        "\"C:\\Windows\\system32\\cmd.exe\" /d /c cd /d \"C:\\Users\\Me\\AppData\\Local\\Programs\\Acme Notes\" && (rd /s /q .native-old & rd \"app\" & cd .. & rd \"Acme Notes\")",
        (try cleanupCommand(arena, cmd, root, &.{ "app\\%PATH%", "app" })).?,
    );
    try testing.expect(try cleanupCommand(arena, cmd, "C:\\", &.{}) == null);
}
