//! Moving a staged app version into place inside an install root:
//!
//!   <root>\<name>.exe   the launcher, at a stable path
//!   <root>\app\         the current version
//!   <root>\app.next\    a staged version, complete once it holds .native-staged
//!   <root>\app.prev\    the version before the last switch
//!
//! The executable inside app\ keeps one path across versions, so the
//! settings Windows keys to that path (firewall rules, GPU preference,
//! compatibility flags) survive updates. The switch renames whole
//! directories. Windows renames a directory even while an executable in
//! it runs, so callers first make sure no process runs from app\; a
//! rename that still fails (another program holding a file open) leaves
//! the install as it was. A journal file covers all the directory
//! renames, and `recover` finishes or undoes an interrupted switch on the
//! next launch.

const std = @import("std");

pub const current = "app";
pub const staged = "app.next";
pub const previous = "app.prev";
pub const journal = ".native-switch";
/// The older backup while app.prev holds the current version.
pub const parked = ".native-switch-prev";
/// Written into app.next last, after every file of the staged version.
pub const staged_marker = ".native-staged";
/// `updated <from> <to>` or `failed <from> <to>`, read once at startup.
pub const update_result = ".native-update-result";

pub const Outcome = enum {
    /// No fresh switch, including a completed recovery.
    nothing_staged,
    /// This launch installed a staged release outside recovery.
    switched,
    /// A rename was blocked. The staged release is still ready to retry.
    busy,
};

/// Finishes an interrupted switch, then moves a complete staged version
/// into place. The caller has checked that no process runs from app\.
/// Journal before moving even the oldest backup. No version is deleted
/// until the staged directory has reached its final name.
pub fn applyStaged(root: std.Io.Dir, io: std.Io) !Outcome {
    return applyStagedWith(root, io, renameDirectory);
}

pub fn applyStagedWith(root: std.Io.Dir, io: std.Io, comptime rename: anytype) !Outcome {
    if (try recoverWith(root, io, rename) == .busy) return .busy;
    if (!exists(root, io, staged ++ "/" ++ staged_marker)) return .nothing_staged;

    try root.writeFile(io, .{ .sub_path = journal, .data = "switching\n" });
    if (exists(root, io, current)) {
        if (exists(root, io, previous)) {
            rename(root, io, previous, parked) catch {
                try root.deleteFile(io, journal);
                return .busy;
            };
        }
        rename(root, io, current, previous) catch {
            try restoreBackup(root, io, rename);
            return .busy;
        };
    }
    return moveStaged(root, io, rename, .switched);
}

/// Both a new switch and recovery reach this point with app vacant.
/// If even the rollback fails, leave the journal for the next launch.
fn moveStaged(root: std.Io.Dir, io: std.Io, comptime rename: anytype, success: Outcome) !Outcome {
    rename(root, io, staged, current) catch |err| {
        if (!exists(root, io, previous)) return err;
        try rename(root, io, previous, current);
        try restoreBackup(root, io, rename);
        return .busy;
    };
    // The new image is already in place. Retry any leftover cleanup on
    // the next launch without changing the result of this switch.
    finishSwitch(root, io) catch {};
    return success;
}

/// app is back at its original name. If restoring the backup is itself
/// blocked, leave both the backup and the journal for recovery.
fn restoreBackup(root: std.Io.Dir, io: std.Io, comptime rename: anytype) !void {
    if (exists(root, io, parked)) try rename(root, io, parked, previous);
    try root.deleteFile(io, journal);
}

fn finishSwitch(root: std.Io.Dir, io: std.Io) !void {
    root.deleteFile(io, current ++ "/" ++ staged_marker) catch {};
    try root.deleteFile(io, journal);
    if (exists(root, io, parked)) try root.deleteTree(io, parked);
}

/// A complete staged version, an interrupted switch or a leftover backup.
pub fn hasPending(root: std.Io.Dir, io: std.Io) bool {
    return exists(root, io, journal) or exists(root, io, parked) or exists(root, io, staged ++ "/" ++ staged_marker);
}

/// Only a journal and a missing app directory identify app.prev as
/// the installed version. A missing or unreadable config alone cannot.
pub fn currentMoved(root: std.Io.Dir, io: std.Io) bool {
    if (!exists(root, io, journal)) return false;
    _ = root.statFile(io, current, .{ .follow_symlinks = false }) catch |err| return err == error.FileNotFound;
    return false;
}

/// An elevated retry needs the installed keys before it can verify the
/// user's release. Restore the original installation without promoting
/// any leftover app.next, even one with a staging marker.
pub fn restoreCurrent(root: std.Io.Dir, io: std.Io) !void {
    if (!currentMoved(root, io)) return;
    try renameDirectory(root, io, previous, current);
    try restoreBackup(root, io, renameDirectory);
}

/// Completes or undoes an interrupted switch and reconciles old backups.
pub fn recover(root: std.Io.Dir, io: std.Io) !void {
    _ = try recoverWith(root, io, renameDirectory);
}

fn recoverWith(root: std.Io.Dir, io: std.Io, comptime rename: anytype) !Outcome {
    if (!exists(root, io, journal)) {
        // A reinstall or an older launcher may have removed the journal
        // before the older backup could be deleted. Keep one backup.
        if (exists(root, io, parked)) {
            if (exists(root, io, previous)) {
                try root.deleteTree(io, parked);
            } else {
                try rename(root, io, parked, previous);
            }
        }
        return .nothing_staged;
    }
    if (!exists(root, io, current)) {
        // Completing an interrupted promotion restores a launchable app.
        // Only a blocked attempt needs a result for the app to report.
        if (exists(root, io, staged ++ "/" ++ staged_marker)) return moveStaged(root, io, rename, .nothing_staged);
        try rename(root, io, previous, current);
    } else if (exists(root, io, previous)) {
        // Both a rollback and a completed promotion can leave these
        // directories and a journal. Clean up without inferring success.
        finishSwitch(root, io) catch |err| {
            if (exists(root, io, staged ++ "/" ++ staged_marker)) return .busy;
            return err;
        };
        return .nothing_staged;
    }
    try restoreBackup(root, io, rename);
    return .nothing_staged;
}

/// Darwin's Zig 0.16 renamePreserve fallback hard-links the source,
/// which only works for files. Use the native exclusive directory rename
/// when exercising the installer on macOS.
pub fn renameDirectory(root: std.Io.Dir, io: std.Io, from: [:0]const u8, to: [:0]const u8) !void {
    if (@import("builtin").os.tag != .macos) return root.renamePreserve(from, root, to, io);
    const Darwin = struct {
        extern "c" fn renameatx_np(c_int, [*:0]const u8, c_int, [*:0]const u8, c_uint) c_int;
    };
    const rename_excl = 4;
    switch (std.posix.errno(Darwin.renameatx_np(root.handle, from.ptr, root.handle, to.ptr, rename_excl))) {
        .SUCCESS => {},
        .EXIST => return error.PathAlreadyExists,
        .NOENT => return error.FileNotFound,
        .ACCES, .PERM => return error.AccessDenied,
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

/// Prepares app.next for a new staged copy, removing an earlier one.
pub fn clearStaged(root: std.Io.Dir, io: std.Io) !void {
    if (exists(root, io, staged)) try root.deleteTree(io, staged);
}

/// Marks app.next complete. Call after every file is in place.
pub fn markStaged(root: std.Io.Dir, io: std.Io) !void {
    try root.writeFile(io, .{ .sub_path = staged ++ "/" ++ staged_marker, .data = "staged\n" });
}

fn exists(root: std.Io.Dir, io: std.Io, sub_path: []const u8) bool {
    root.access(io, sub_path, .{}) catch return false;
    return true;
}

fn writeVersion(root: std.Io.Dir, io: std.Io, comptime dir: []const u8, version: []const u8) !void {
    try root.createDirPath(io, dir ++ "/bin");
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/bin/version.txt", .{dir});
    defer std.testing.allocator.free(path);
    try root.writeFile(io, .{ .sub_path = path, .data = version });
}

fn readVersion(root: std.Io.Dir, io: std.Io, dir: []const u8) ![]u8 {
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/bin/version.txt", .{dir});
    defer std.testing.allocator.free(path);
    return root.readFileAlloc(io, path, std.testing.allocator, .limited(64));
}

test "a first install moves the staged version into place" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try writeVersion(tmp.dir, io, staged, "1.0.0");
    try std.testing.expectEqual(Outcome.nothing_staged, try applyStaged(tmp.dir, io));
    try markStaged(tmp.dir, io);
    try std.testing.expectEqual(Outcome.switched, try applyStaged(tmp.dir, io));
    const version = try readVersion(tmp.dir, io, current);
    defer std.testing.allocator.free(version);
    try std.testing.expectEqualStrings("1.0.0", version);
    try std.testing.expect(!exists(tmp.dir, io, staged));
    try std.testing.expect(!exists(tmp.dir, io, journal));
    try std.testing.expect(!exists(tmp.dir, io, current ++ "/" ++ staged_marker));
}

test "a switch keeps the previous version and replaces an older one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try writeVersion(tmp.dir, io, previous, "0.9.0");
    try writeVersion(tmp.dir, io, current, "1.0.0");
    try writeVersion(tmp.dir, io, staged, "1.1.0");
    try markStaged(tmp.dir, io);
    try std.testing.expectEqual(Outcome.switched, try applyStaged(tmp.dir, io));
    const now = try readVersion(tmp.dir, io, current);
    defer std.testing.allocator.free(now);
    const before = try readVersion(tmp.dir, io, previous);
    defer std.testing.allocator.free(before);
    try std.testing.expectEqualStrings("1.1.0", now);
    try std.testing.expectEqualStrings("1.0.0", before);
}

test "recovery finishes a switch interrupted between its renames" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    // A crash after app -> app.prev and before app.next -> app.
    try writeVersion(tmp.dir, io, previous, "1.0.0");
    try writeVersion(tmp.dir, io, staged, "1.1.0");
    try markStaged(tmp.dir, io);
    try tmp.dir.writeFile(io, .{ .sub_path = journal, .data = "switching\n" });
    try recover(tmp.dir, io);
    const version = try readVersion(tmp.dir, io, current);
    defer std.testing.allocator.free(version);
    try std.testing.expectEqualStrings("1.1.0", version);
    try std.testing.expect(!exists(tmp.dir, io, journal));
}

test "recovery restores the previous version when the staged copy is gone" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try writeVersion(tmp.dir, io, previous, "1.0.0");
    try tmp.dir.writeFile(io, .{ .sub_path = journal, .data = "switching\n" });
    try recover(tmp.dir, io);
    const version = try readVersion(tmp.dir, io, current);
    defer std.testing.allocator.free(version);
    try std.testing.expectEqualStrings("1.0.0", version);
}

test "a complete staged copy and a journal each count as pending" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try writeVersion(tmp.dir, io, current, "1.0.0");
    try std.testing.expect(!hasPending(tmp.dir, io));
    try writeVersion(tmp.dir, io, staged, "1.1.0");
    try std.testing.expect(!hasPending(tmp.dir, io));
    try markStaged(tmp.dir, io);
    try std.testing.expect(hasPending(tmp.dir, io));
    try clearStaged(tmp.dir, io);
    try tmp.dir.writeFile(io, .{ .sub_path = journal, .data = "switching\n" });
    try std.testing.expect(hasPending(tmp.dir, io));
}

test "an incomplete staged copy is never switched in" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try writeVersion(tmp.dir, io, current, "1.0.0");
    try writeVersion(tmp.dir, io, staged, "1.1.0");
    try std.testing.expectEqual(Outcome.nothing_staged, try applyStaged(tmp.dir, io));
    const version = try readVersion(tmp.dir, io, current);
    defer std.testing.allocator.free(version);
    try std.testing.expectEqualStrings("1.0.0", version);
    try clearStaged(tmp.dir, io);
    try std.testing.expect(!exists(tmp.dir, io, staged));
}

// A held file prevents a whole directory rename. All other moves still
// use the filesystem, including the exclusive check on the destination.
fn blockRename(comptime source: ?[]const u8, comptime destination: ?[]const u8) @TypeOf(renameDirectory) {
    return struct {
        fn move(root: std.Io.Dir, io: std.Io, from: [:0]const u8, to: [:0]const u8) !void {
            if ((source == null or std.mem.eql(u8, from, source.?)) and
                (destination == null or std.mem.eql(u8, to, destination.?))) return error.AccessDenied;
            return renameDirectory(root, io, from, to);
        }
    }.move;
}

fn prepareSwitch(root: std.Io.Dir) !void {
    const io = std.testing.io;
    try writeVersion(root, io, previous, "0.9.0");
    try writeVersion(root, io, current, "1.0.0");
    try writeVersion(root, io, staged, "1.1.0");
    try markStaged(root, io);
}

fn expectVersion(root: std.Io.Dir, dir: []const u8, expected: []const u8) !void {
    const version = try readVersion(root, std.testing.io, dir);
    defer std.testing.allocator.free(version);
    try std.testing.expectEqualStrings(expected, version);
}

fn expectUnchanged(root: std.Io.Dir) !void {
    const io = std.testing.io;
    try expectVersion(root, current, "1.0.0");
    try expectVersion(root, staged, "1.1.0");
    try expectVersion(root, previous, "0.9.0");
    try std.testing.expect(exists(root, io, staged ++ "/" ++ staged_marker));
    try std.testing.expect(!exists(root, io, parked));
    try std.testing.expect(!exists(root, io, journal));
}

fn expectBusy(comptime source: []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try prepareSwitch(tmp.dir);
    try std.testing.expectEqual(Outcome.busy, try applyStagedWith(tmp.dir, std.testing.io, blockRename(source, null)));
    try expectUnchanged(tmp.dir);
    try std.testing.expectEqual(Outcome.switched, try applyStaged(tmp.dir, std.testing.io));
    try expectVersion(tmp.dir, current, "1.1.0");
    try expectVersion(tmp.dir, previous, "1.0.0");
}

test "a busy previous version prevents the switch without losing the backup" {
    try expectBusy(previous);
}

test "a busy current version keeps the older backup" {
    try expectBusy(current);
}

test "a busy staged version rolls back both renames" {
    try expectBusy(staged);
}

test "recovery rolls back when the staged version is still busy" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try writeVersion(tmp.dir, io, previous, "1.0.0");
    try writeVersion(tmp.dir, io, staged, "1.1.0");
    try markStaged(tmp.dir, io);
    try tmp.dir.writeFile(io, .{ .sub_path = journal, .data = "switching\n" });
    try std.testing.expectEqual(Outcome.busy, try recoverWith(tmp.dir, io, blockRename(staged, current)));
    try expectVersion(tmp.dir, current, "1.0.0");
    try expectVersion(tmp.dir, staged, "1.1.0");
    try std.testing.expect(exists(tmp.dir, io, staged ++ "/" ++ staged_marker));
    try std.testing.expect(!exists(tmp.dir, io, previous));
    try std.testing.expect(!exists(tmp.dir, io, journal));
}

test "a blocked rollback keeps the journal and both backups until recovery succeeds" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try prepareSwitch(tmp.dir);
    const blocked = blockRename(null, current);
    try std.testing.expectError(error.AccessDenied, applyStagedWith(tmp.dir, io, blocked));
    try std.testing.expectError(error.AccessDenied, recoverWith(tmp.dir, io, blocked));
    try expectVersion(tmp.dir, parked, "0.9.0");
    try std.testing.expect(!exists(tmp.dir, io, current));
    try expectVersion(tmp.dir, previous, "1.0.0");
    try expectVersion(tmp.dir, staged, "1.1.0");
    try std.testing.expect(exists(tmp.dir, io, journal));
    try std.testing.expectEqual(Outcome.busy, try applyStagedWith(tmp.dir, io, blockRename(staged, current)));
    try expectUnchanged(tmp.dir);
}

test "recovery never drops the journal without a launchable directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = journal, .data = "switching\n" });
    try std.testing.expectError(error.FileNotFound, recover(tmp.dir, io));
    try std.testing.expect(exists(tmp.dir, io, journal));
}

test "recovery restores a backup parked before moving the current version" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try prepareSwitch(tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = journal, .data = "switching\n" });
    try renameDirectory(tmp.dir, io, previous, parked);
    try recover(tmp.dir, io);
    try expectUnchanged(tmp.dir);
}

test "recovery completes an interrupted switch and retires the older backup" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try prepareSwitch(tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = journal, .data = "switching\n" });
    try renameDirectory(tmp.dir, io, previous, parked);
    try renameDirectory(tmp.dir, io, current, previous);
    try std.testing.expectEqual(Outcome.nothing_staged, try applyStaged(tmp.dir, io));
    try expectVersion(tmp.dir, current, "1.1.0");
    try expectVersion(tmp.dir, previous, "1.0.0");
    try std.testing.expect(!exists(tmp.dir, io, staged));
    try std.testing.expect(!exists(tmp.dir, io, parked));
    try std.testing.expect(!exists(tmp.dir, io, journal));
}

test "a blocked recovery without app.next preserves both backups until retry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try writeVersion(tmp.dir, io, previous, "1.0.0");
    try writeVersion(tmp.dir, io, parked, "0.9.0");
    try tmp.dir.writeFile(io, .{ .sub_path = journal, .data = "switching\n" });
    try std.testing.expectError(error.AccessDenied, recoverWith(tmp.dir, io, blockRename(previous, current)));
    try std.testing.expect(!exists(tmp.dir, io, current));
    try std.testing.expect(!exists(tmp.dir, io, staged));
    try expectVersion(tmp.dir, previous, "1.0.0");
    try expectVersion(tmp.dir, parked, "0.9.0");
    try std.testing.expect(exists(tmp.dir, io, journal));
    try recover(tmp.dir, io);
    try expectVersion(tmp.dir, current, "1.0.0");
    try expectVersion(tmp.dir, previous, "0.9.0");
    try std.testing.expect(!exists(tmp.dir, io, parked));
    try std.testing.expect(!exists(tmp.dir, io, journal));
}

test "a newer staged release can switch after earlier backup cleanup was deferred" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try prepareSwitch(tmp.dir);

    // Model a successful switch whose parked backup could not be deleted.
    try tmp.dir.writeFile(io, .{ .sub_path = journal, .data = "switching\n" });
    try renameDirectory(tmp.dir, io, previous, parked);
    try renameDirectory(tmp.dir, io, current, previous);
    try renameDirectory(tmp.dir, io, staged, current);
    try tmp.dir.deleteFile(io, current ++ "/" ++ staged_marker);

    // The running 1.1.0 app is allowed to stage another release.
    try writeVersion(tmp.dir, io, staged, "1.2.0");
    try markStaged(tmp.dir, io);
    try std.testing.expectEqual(Outcome.switched, try applyStaged(tmp.dir, io));
    try expectVersion(tmp.dir, current, "1.2.0");
    try expectVersion(tmp.dir, previous, "1.1.0");
    try std.testing.expect(!exists(tmp.dir, io, staged));
    try std.testing.expect(!exists(tmp.dir, io, parked));
    try std.testing.expect(!exists(tmp.dir, io, journal));
}

test "a parked backup without a journal does not block the next update" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try prepareSwitch(tmp.dir);
    try renameDirectory(tmp.dir, io, previous, parked);
    try std.testing.expectEqual(Outcome.switched, try applyStaged(tmp.dir, io));
    try expectVersion(tmp.dir, current, "1.1.0");
    try expectVersion(tmp.dir, previous, "1.0.0");
    try std.testing.expect(!exists(tmp.dir, io, parked));
    try std.testing.expect(!hasPending(tmp.dir, io));
}

test "without a journal the only backup returns to app.prev" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try writeVersion(tmp.dir, io, current, "1.0.0");
    try writeVersion(tmp.dir, io, parked, "0.9.0");
    try std.testing.expect(hasPending(tmp.dir, io));
    try std.testing.expectEqual(Outcome.nothing_staged, try applyStaged(tmp.dir, io));
    try expectVersion(tmp.dir, previous, "0.9.0");
    try std.testing.expect(!exists(tmp.dir, io, parked));
    try std.testing.expect(!hasPending(tmp.dir, io));
}

test "without a journal app.prev takes precedence over the parked backup" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try writeVersion(tmp.dir, io, current, "1.1.0");
    try writeVersion(tmp.dir, io, previous, "1.0.0");
    try writeVersion(tmp.dir, io, parked, "0.9.0");
    try recover(tmp.dir, io);
    try expectVersion(tmp.dir, previous, "1.0.0");
    try std.testing.expect(!exists(tmp.dir, io, parked));
}

test "retrying deferred cleanup does not report a completed update again" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try prepareSwitch(tmp.dir);
    const BlockedBackup = struct {
        fn delete(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8) std.Io.Dir.DeleteFileError!void {
            if (std.mem.eql(u8, path, "version.txt")) return error.AccessDenied;
            return std.testing.io.vtable.dirDeleteFile(userdata, dir, path);
        }
    };
    var table = io.vtable.*;
    table.dirDeleteFile = BlockedBackup.delete;
    const blocked_io: std.Io = .{ .userdata = io.userdata, .vtable = &table };
    try std.testing.expectEqual(Outcome.switched, try applyStaged(tmp.dir, blocked_io));
    try expectVersion(tmp.dir, parked, "0.9.0");
    try std.testing.expect(!exists(tmp.dir, io, journal));
    try std.testing.expectEqual(Outcome.nothing_staged, try applyStaged(tmp.dir, io));
    try std.testing.expect(!exists(tmp.dir, io, parked));
    try std.testing.expect(!hasPending(tmp.dir, io));
}
