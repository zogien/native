//! The install step of `<name>.exe --apply-elevated <pid> <staging dir>`,
//! the launcher an installation for all users starts with administrator
//! approval when its app asks to restart into a staged release (main.zig
//! waits for the app and checks the elevation and the installation first).
//!
//! The staging directory belongs to the user, so nothing in it is trusted:
//! the signed feed is copied into the root, where only administrators
//! write, and verified there again with the keys the INSTALLED version
//! carries; the archive is copied next to it, bounded by the size the feed
//! signed, and its SHA-256 is taken from that copy. Only the copies are
//! read after that. The release unpacks into `app.next\`, passes the same
//! checks the updater ran when it staged it (release_check.zig), and
//! switches in. Any failure leaves `app\` as it was.

const std = @import("std");
const feed = @import("update_feed");
const install_config = @import("config.zig");
const install_switch = @import("switch.zig");
const machine = @import("machine.zig");
const release_check = @import("release_check.zig");

pub const ApplyError = error{
    /// The installed version names no update keys.
    NoUpdateKeys,
    /// The release is not newer than the installed version.
    NotNewer,
    ArchiveSize,
    ArchiveDigest,
    ArchiveInvalid,
    /// A file of the installed version is held open.
    InstallFolderInUse,
};

/// Installs the release staged in `staging` into the installation at
/// `root`, for `target` (the release target this launcher's build
/// installs), and records `updated <from> <to>` for the app to report.
pub fn apply(gpa: std.mem.Allocator, io: std.Io, root: std.Io.Dir, staging: std.Io.Dir, target: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try install_switch.restoreCurrent(root, io);
    const installed_bytes = try root.readFileAlloc(io, install_switch.current ++ "/" ++ install_config.file_name, arena, .limited(install_config.max_config_bytes));
    const installed = (try install_config.parse(arena, installed_bytes)).value;
    if (installed.update_public_keys.len == 0) return error.NoUpdateKeys;

    defer root.deleteFile(io, machine.root_feed_copy) catch {};
    defer root.deleteFile(io, machine.root_archive_copy) catch {};

    const feed_bytes = staging.readFileAlloc(io, machine.staging_feed, arena, .limited(feed.max_envelope_bytes + 1)) catch |err| switch (err) {
        error.StreamTooLong => return error.InvalidUpdateFeed,
        else => return err,
    };
    try root.writeFile(io, .{ .sub_path = machine.root_feed_copy, .data = feed_bytes });
    const envelope = try root.readFileAlloc(io, machine.root_feed_copy, arena, .limited(feed.max_envelope_bytes + 1));
    // The URL is not fetched here; a release signed for a loopback test
    // server installs like any other.
    const verified = try feed.verifyEnvelopeWithPolicy(arena, envelope, installed.update_public_keys, .{ .allow_loopback_http = true });
    const release = verified.release;
    if (!try feed.releaseApplies(release, installed.bundle_id, installed.version, target)) return error.NotNewer;

    try copyArchive(io, staging, root, release.archive_bytes);
    if (!try archiveDigestMatches(io, root, release.sha256)) return error.ArchiveDigest;

    try install_switch.recover(root, io);
    try install_switch.clearStaged(root, io);
    try root.createDirPath(io, install_switch.staged);
    {
        var staged = try root.openDir(io, install_switch.staged, .{});
        defer staged.close(io);
        var archive = try root.openFile(io, machine.root_archive_copy, .{});
        defer archive.close(io);
        var buffer: [64 * 1024]u8 = undefined;
        var reader = archive.reader(io, &buffer);
        std.zip.extract(staged, &reader, .{}) catch {
            install_switch.clearStaged(root, io) catch {};
            return error.ArchiveInvalid;
        };
    }
    release_check.checkStaged(io, root, .{
        .bundle_id = installed.bundle_id,
        .name = installed.name,
        .executable = installed.executable,
        .version = release.version,
    }) catch |err| {
        install_switch.clearStaged(root, io) catch {};
        return err;
    };
    try install_switch.markStaged(root, io);
    const outcome = install_switch.applyStaged(root, io) catch |err| {
        install_switch.restoreCurrent(root, io) catch {};
        install_switch.clearStaged(root, io) catch {};
        return err;
    };
    switch (outcome) {
        .switched => {},
        .busy, .nothing_staged => {
            install_switch.clearStaged(root, io) catch {};
            return error.InstallFolderInUse;
        },
    }
    const record = try std.fmt.allocPrint(arena, "updated {s} {s}\n", .{ installed.version, release.version });
    root.writeFile(io, .{ .sub_path = install_switch.update_result, .data = record }) catch {};
}

/// Copies the staged archive into the root, refusing one whose size is
/// not the size the feed signed.
fn copyArchive(io: std.Io, staging: std.Io.Dir, root: std.Io.Dir, size: u64) !void {
    var source = try staging.openFile(io, machine.staging_archive, .{});
    defer source.close(io);
    if ((try source.stat(io)).size != size) return error.ArchiveSize;
    var read_buffer: [64 * 1024]u8 = undefined;
    var reader = source.reader(io, &read_buffer);
    var destination = try root.createFile(io, machine.root_archive_copy, .{ .truncate = true });
    defer destination.close(io);
    var write_buffer: [64 * 1024]u8 = undefined;
    var writer = destination.writer(io, &write_buffer);
    var remaining = size;
    var chunk: [64 * 1024]u8 = undefined;
    while (remaining > 0) {
        const count: usize = @intCast(@min(remaining, chunk.len));
        reader.interface.readSliceAll(chunk[0..count]) catch return error.ArchiveSize;
        try writer.interface.writeAll(chunk[0..count]);
        remaining -= count;
    }
    try writer.interface.flush();
}

fn archiveDigestMatches(io: std.Io, root: std.Io.Dir, expected_hex: []const u8) !bool {
    var archive = try root.openFile(io, machine.root_archive_copy, .{});
    defer archive.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var reader = archive.reader(io, &buffer);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        const count = try reader.interface.readSliceShort(&chunk);
        if (count == 0) break;
        hasher.update(chunk[0..count]);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const actual = std.fmt.bytesToHex(digest, .lower);
    return expected_hex.len == actual.len and std.crypto.timing_safe.eql([64]u8, actual, expected_hex[0..64].*);
}

// ---------------------------------------------------------------------------
// Tests

const Ed25519 = std.crypto.sign.Ed25519;
const test_target = "windows-x86_64";

const TestEntry = struct { name: []const u8, data: []const u8 };

/// A stored (uncompressed) ZIP of `entries`, as std.zip reads it.
fn testZip(allocator: std.mem.Allocator, entries: []const TestEntry) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const writer = &out.writer;
    var offsets: [8]u32 = undefined;
    for (entries, 0..) |entry, index| {
        offsets[index] = @intCast(out.written().len);
        try writer.writeAll(&std.zip.local_file_header_sig);
        try writer.writeInt(u16, 20, .little);
        try writer.writeInt(u16, 0, .little);
        try writer.writeInt(u16, @intFromEnum(std.zip.CompressionMethod.store), .little);
        try writer.writeInt(u16, 0, .little);
        try writer.writeInt(u16, 0x21, .little);
        try writer.writeInt(u32, std.hash.Crc32.hash(entry.data), .little);
        try writer.writeInt(u32, @intCast(entry.data.len), .little);
        try writer.writeInt(u32, @intCast(entry.data.len), .little);
        try writer.writeInt(u16, @intCast(entry.name.len), .little);
        try writer.writeInt(u16, 0, .little);
        try writer.writeAll(entry.name);
        try writer.writeAll(entry.data);
    }
    const central_offset = out.written().len;
    for (entries, 0..) |entry, index| {
        try writer.writeAll(&std.zip.central_file_header_sig);
        try writer.writeInt(u16, 20, .little);
        try writer.writeInt(u16, 20, .little);
        try writer.writeInt(u16, 0, .little);
        try writer.writeInt(u16, @intFromEnum(std.zip.CompressionMethod.store), .little);
        try writer.writeInt(u16, 0, .little);
        try writer.writeInt(u16, 0x21, .little);
        try writer.writeInt(u32, std.hash.Crc32.hash(entry.data), .little);
        try writer.writeInt(u32, @intCast(entry.data.len), .little);
        try writer.writeInt(u32, @intCast(entry.data.len), .little);
        try writer.writeInt(u16, @intCast(entry.name.len), .little);
        try writer.writeInt(u16, 0, .little);
        try writer.writeInt(u16, 0, .little);
        try writer.writeInt(u16, 0, .little);
        try writer.writeInt(u16, 0, .little);
        try writer.writeInt(u32, 0, .little);
        try writer.writeInt(u32, offsets[index], .little);
        try writer.writeAll(entry.name);
    }
    const central_size = out.written().len - central_offset;
    try writer.writeAll(&std.zip.end_record_sig);
    try writer.writeInt(u16, 0, .little);
    try writer.writeInt(u16, 0, .little);
    try writer.writeInt(u16, @intCast(entries.len), .little);
    try writer.writeInt(u16, @intCast(entries.len), .little);
    try writer.writeInt(u32, @intCast(central_size), .little);
    try writer.writeInt(u32, @intCast(central_offset), .little);
    try writer.writeInt(u16, 0, .little);
    return out.toOwnedSlice();
}

fn testConfigBytes(allocator: std.mem.Allocator, version: []const u8, keys: []const u8) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    try install_config.write(.{
        .bundle_id = "dev.example.notes",
        .name = "notes",
        .display_name = "Acme Notes",
        .version = version,
        .executable = "notes.exe",
        .update_public_keys = keys,
    }, &writer.writer);
    return writer.toOwnedSlice();
}

const TestRelease = struct {
    signer: Ed25519.KeyPair,
    bundle_id: []const u8 = "dev.example.notes",
    target: []const u8 = test_target,
    /// The version the feed names.
    version: []const u8 = "1.1.0",
    /// The version the image's install configuration names.
    image_version: ?[]const u8 = null,
    /// Sign a digest of other bytes than the archive's.
    wrong_digest: bool = false,
    allow_downgrade: bool = false,
};

const TestInstall = struct {
    tmp: std.testing.TmpDir,
    root: std.Io.Dir,
    staging: std.Io.Dir,

    fn init(keys: []const u8) !TestInstall {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "root/app/bin");
        try tmp.dir.createDirPath(io, "staging");
        const config = try testConfigBytes(std.testing.allocator, "1.0.0", keys);
        defer std.testing.allocator.free(config);
        try tmp.dir.writeFile(io, .{ .sub_path = "root/app/" ++ install_config.file_name, .data = config });
        try tmp.dir.writeFile(io, .{ .sub_path = "root/app/bin/version.txt", .data = "1.0.0" });
        return .{
            .tmp = tmp,
            .root = try tmp.dir.openDir(io, "root", .{}),
            .staging = try tmp.dir.openDir(io, "staging", .{}),
        };
    }

    pub fn deinit(self: *TestInstall) void {
        self.root.close(std.testing.io);
        self.staging.close(std.testing.io);
        self.tmp.cleanup();
    }

    /// Writes release.zip and feed.json into the staging directory, as
    /// the updater stages them.
    fn stage(self: *TestInstall, release: TestRelease) !void {
        const allocator = std.testing.allocator;
        const io = std.testing.io;
        const image_version = release.image_version orelse release.version;
        const config = try testConfigBytes(allocator, image_version, "");
        defer allocator.free(config);
        const header = release_check.testPeHeader(release_check.expected_machine);
        const zip = try testZip(allocator, &.{
            .{ .name = install_config.file_name, .data = config },
            .{ .name = release_check.launcher_in_image, .data = "launcher" },
            .{ .name = "bin/notes.exe", .data = &header },
            .{ .name = "bin/version.txt", .data = image_version },
        });
        defer allocator.free(zip);
        try self.staging.writeFile(io, .{ .sub_path = machine.staging_archive, .data = zip });

        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(if (release.wrong_digest) "other bytes" else zip, &digest, .{});
        const payload = try std.fmt.allocPrint(allocator, "{{\"bundle_id\":\"{s}\",\"version\":\"{s}\",\"target\":\"{s}\",\"archive_url\":\"https://example.com/notes.zip\",\"archive_bytes\":{d},\"sha256\":\"{s}\",\"allow_downgrade\":{}}}", .{
            release.bundle_id, release.version, release.target, zip.len, &std.fmt.bytesToHex(digest, .lower), release.allow_downgrade,
        });
        defer allocator.free(payload);
        const envelope = try feed.testEnvelopeAlloc(allocator, release.signer, payload);
        defer allocator.free(envelope);
        try self.staging.writeFile(io, .{ .sub_path = machine.staging_feed, .data = envelope });
    }

    pub fn installedVersion(self: *TestInstall, buffer: []u8) ![]const u8 {
        return self.root.readFile(std.testing.io, install_switch.current ++ "/bin/version.txt", buffer);
    }

    /// `app\` still holds 1.0.0, and nothing of the attempt is left behind.
    fn expectUnchanged(self: *TestInstall) !void {
        const io = std.testing.io;
        var buffer: [16]u8 = undefined;
        try std.testing.expectEqualStrings("1.0.0", try self.installedVersion(&buffer));
        try std.testing.expectError(error.FileNotFound, self.root.access(io, install_switch.staged, .{}));
        try std.testing.expectError(error.FileNotFound, self.root.access(io, machine.root_feed_copy, .{}));
        try std.testing.expectError(error.FileNotFound, self.root.access(io, machine.root_archive_copy, .{}));
        try std.testing.expectError(error.FileNotFound, self.root.access(io, install_switch.update_result, .{}));
    }
};

fn testKeys() !struct { trusted: Ed25519.KeyPair, other: Ed25519.KeyPair } {
    return .{
        .trusted = try Ed25519.KeyPair.generateDeterministic([_]u8{0x71} ** Ed25519.KeyPair.seed_length),
        .other = try Ed25519.KeyPair.generateDeterministic([_]u8{0x72} ** Ed25519.KeyPair.seed_length),
    };
}

test "a signed, newer release for this app switches in and is recorded" {
    const keys = try testKeys();
    var key_buffer: [44]u8 = undefined;
    var install = try TestInstall.init(feed.testPublicKey(keys.trusted, &key_buffer));
    defer install.deinit();
    try install.stage(.{ .signer = keys.trusted });
    try apply(std.testing.allocator, std.testing.io, install.root, install.staging, test_target);

    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("1.1.0", try install.installedVersion(&buffer));
    try std.testing.expectEqualStrings("updated 1.0.0 1.1.0\n", try install.root.readFile(std.testing.io, install_switch.update_result, &buffer));
    try std.testing.expectError(error.FileNotFound, install.root.access(std.testing.io, machine.root_feed_copy, .{}));
    try std.testing.expectError(error.FileNotFound, install.root.access(std.testing.io, machine.root_archive_copy, .{}));
    try install.root.access(std.testing.io, install_switch.previous ++ "/bin/version.txt", .{});
}

test "a parked backup without a journal does not block a signed elevated update" {
    const keys = try testKeys();
    var key_buffer: [44]u8 = undefined;
    var install = try TestInstall.init(feed.testPublicKey(keys.trusted, &key_buffer));
    defer install.deinit();
    const io = std.testing.io;
    try install.root.createDirPath(io, install_switch.parked ++ "/bin");
    try install.stage(.{ .signer = keys.trusted });
    try apply(std.testing.allocator, io, install.root, install.staging, test_target);
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("1.1.0", try install.installedVersion(&buffer));
    try std.testing.expectError(error.FileNotFound, install.root.access(io, install_switch.parked, .{}));
}

test "the elevated installer accepts a signed rollback" {
    const keys = try testKeys();
    var key_buffer: [44]u8 = undefined;
    var install = try TestInstall.init(feed.testPublicKey(keys.trusted, &key_buffer));
    defer install.deinit();
    try install.stage(.{ .signer = keys.trusted, .version = "0.9.0", .allow_downgrade = true });
    try apply(std.testing.allocator, std.testing.io, install.root, install.staging, test_target);
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("0.9.0", try install.installedVersion(&buffer));
}

test "a release the installed keys did not sign, or that does not fit, is refused with app unchanged" {
    const keys = try testKeys();
    var key_buffer: [44]u8 = undefined;
    const trusted = feed.testPublicKey(keys.trusted, &key_buffer);
    const Case = struct { release: TestRelease, expected: anyerror };
    const cases = [_]Case{
        .{ .release = .{ .signer = keys.other }, .expected = error.InvalidUpdateSignature },
        .{ .release = .{ .signer = keys.trusted, .bundle_id = "dev.example.other" }, .expected = error.UpdateBundleMismatch },
        .{ .release = .{ .signer = keys.trusted, .target = "windows-aarch64" }, .expected = error.UpdateTargetMismatch },
        .{ .release = .{ .signer = keys.trusted, .image_version = "1.2.0" }, .expected = error.WrongVersion },
        .{ .release = .{ .signer = keys.trusted, .wrong_digest = true }, .expected = error.ArchiveDigest },
        .{ .release = .{ .signer = keys.trusted, .version = "0.9.0" }, .expected = error.NotNewer },
        .{ .release = .{ .signer = keys.trusted, .version = "1.0.0" }, .expected = error.NotNewer },
    };
    for (cases) |case| {
        var install = try TestInstall.init(trusted);
        defer install.deinit();
        try install.stage(case.release);
        try std.testing.expectError(case.expected, apply(std.testing.allocator, std.testing.io, install.root, install.staging, test_target));
        try install.expectUnchanged();
    }
}

test "an installation without update keys, or a staged archive of another size, installs nothing" {
    const keys = try testKeys();
    var key_buffer: [44]u8 = undefined;
    {
        var install = try TestInstall.init("");
        defer install.deinit();
        try install.stage(.{ .signer = keys.trusted });
        try std.testing.expectError(error.NoUpdateKeys, apply(std.testing.allocator, std.testing.io, install.root, install.staging, test_target));
        try install.expectUnchanged();
    }
    {
        var install = try TestInstall.init(feed.testPublicKey(keys.trusted, &key_buffer));
        defer install.deinit();
        try install.stage(.{ .signer = keys.trusted });
        // The user's staging directory changed after the updater checked it.
        var file = try install.staging.openFile(std.testing.io, machine.staging_archive, .{ .mode = .read_write });
        defer file.close(std.testing.io);
        try file.setLength(std.testing.io, 10);
        try std.testing.expectError(error.ArchiveSize, apply(std.testing.allocator, std.testing.io, install.root, install.staging, test_target));
        try install.expectUnchanged();
    }
}

/// Also used by the launcher test so it enters through --apply-elevated
/// with a real signed feed and archive.
pub fn testInterruptedInstall() !TestInstall {
    const io = std.testing.io;
    const keys = try testKeys();
    var key_buffer: [44]u8 = undefined;
    var install = try TestInstall.init(feed.testPublicKey(keys.trusted, &key_buffer));
    errdefer install.deinit();
    try install.stage(.{ .signer = keys.trusted });
    try install.root.writeFile(io, .{ .sub_path = install_switch.journal, .data = "switching\n" });
    try install_switch.renameDirectory(install.root, io, install_switch.current, install_switch.previous);
    return install;
}

test "elevated retry recovers a journal when app was already moved" {
    const io = std.testing.io;
    var install = try testInterruptedInstall();
    defer install.deinit();
    try apply(std.testing.allocator, io, install.root, install.staging, test_target);

    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("1.1.0", try install.installedVersion(&buffer));
    try std.testing.expectEqualStrings("1.0.0", try install.root.readFile(io, install_switch.previous ++ "/bin/version.txt", &buffer));
    try std.testing.expectEqualStrings("updated 1.0.0 1.1.0\n", try install.root.readFile(io, install_switch.update_result, &buffer));
    try std.testing.expectError(error.FileNotFound, install.root.access(io, install_switch.journal, .{}));
}

test "an elevated retry trusts the moved installation even when app.next has different keys" {
    const io = std.testing.io;
    const keys = try testKeys();
    var install = try testInterruptedInstall();
    defer install.deinit();
    var key_buffer: [44]u8 = undefined;
    const config = try testConfigBytes(std.testing.allocator, "1.0.0", feed.testPublicKey(keys.other, &key_buffer));
    defer std.testing.allocator.free(config);
    try install.root.createDirPath(io, install_switch.staged);
    try install.root.writeFile(io, .{ .sub_path = install_switch.staged ++ "/" ++ install_config.file_name, .data = config });
    try install_switch.markStaged(install.root, io);
    try install.stage(.{ .signer = keys.other });

    try std.testing.expectError(error.InvalidUpdateSignature, apply(std.testing.allocator, io, install.root, install.staging, test_target));
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("1.0.0", try install.installedVersion(&buffer));
    try std.testing.expectError(error.FileNotFound, install.root.access(io, install_switch.journal, .{}));
    try std.testing.expectError(error.FileNotFound, install.root.access(io, install_switch.update_result, .{}));
}
