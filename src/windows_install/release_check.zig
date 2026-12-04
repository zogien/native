//! The checks a release unpacked into an `app.next\` must pass before it
//! is marked staged, shared by the updater that stages a release in the
//! app's process and the elevated launcher that installs one for all
//! users: the release must be this app, at the version its signed feed
//! named, with the same launcher name and executable, carry a launcher,
//! and hold an executable built for this architecture.

const std = @import("std");
const builtin = @import("builtin");
const install_config = @import("config.zig");
const install_switch = @import("switch.zig");

pub const launcher_in_image = "native-launcher.exe";

pub const Expected = struct {
    bundle_id: []const u8,
    /// The launcher's name (`<name>.exe`).
    name: []const u8,
    executable: []const u8,
    /// The version the signed feed named.
    version: []const u8,
};

pub const CheckError = error{ WrongApp, WrongVersion, WrongExecutable, WrongArchitecture };

/// Checks `<dir>\app.next\` against `expected`.
pub fn checkStaged(io: std.Io, dir: std.Io.Dir, expected: Expected) !void {
    var config_buffer: [install_config.max_config_bytes]u8 = undefined;
    const config_bytes = try dir.readFile(io, install_switch.staged ++ "/" ++ install_config.file_name, &config_buffer);
    var parsed = try install_config.parse(std.heap.page_allocator, config_bytes);
    defer parsed.deinit();
    const config = parsed.value;
    if (!std.mem.eql(u8, config.bundle_id, expected.bundle_id)) return error.WrongApp;
    if (!std.mem.eql(u8, config.version, expected.version)) return error.WrongVersion;
    if (!std.mem.eql(u8, config.name, expected.name) or !std.ascii.eqlIgnoreCase(config.executable, expected.executable)) return error.WrongExecutable;
    try dir.access(io, install_switch.staged ++ "/" ++ launcher_in_image, .{});
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const executable = try std.fmt.bufPrint(&path_buffer, "{s}/bin/{s}", .{ install_switch.staged, config.executable });
    var header: [4096]u8 = undefined;
    const header_len = (try dir.readFile(io, executable, &header)).len;
    if (peMachine(header[0..header_len]) != expected_machine) return error.WrongArchitecture;
}

/// The PE machine this build's executables carry.
pub const expected_machine: u16 = switch (builtin.cpu.arch) {
    .aarch64 => 0xaa64,
    else => 0x8664,
};

pub fn peMachine(header: []const u8) ?u16 {
    if (header.len < 0x40 or header[0] != 'M' or header[1] != 'Z') return null;
    const pe_offset: usize = std.mem.readInt(u32, header[0x3c..0x40], .little);
    if (pe_offset + 6 > header.len or !std.mem.eql(u8, header[pe_offset..][0..4], "PE\x00\x00")) return null;
    return std.mem.readInt(u16, header[pe_offset + 4 ..][0..2], .little);
}

/// A minimal PE header for `machine`, for tests that stage executables.
pub fn testPeHeader(machine: u16) [0x100]u8 {
    var header = [_]u8{0} ** 0x100;
    header[0] = 'M';
    header[1] = 'Z';
    std.mem.writeInt(u32, header[0x3c..0x40], 0x80, .little);
    @memcpy(header[0x80..0x84], "PE\x00\x00");
    std.mem.writeInt(u16, header[0x84..0x86], machine, .little);
    return header;
}

test "the PE machine field names the executable's architecture" {
    const header = testPeHeader(0xaa64);
    try std.testing.expectEqual(@as(?u16, 0xaa64), peMachine(&header));
    try std.testing.expectEqual(@as(?u16, null), peMachine("MZ-short"));
}

test "a staged release must be this app, at the signed version, for this architecture" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, install_switch.staged ++ "/bin");
    var config_writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer config_writer.deinit();
    try install_config.write(.{ .bundle_id = "dev.example.notes", .name = "notes", .display_name = "Notes", .version = "1.1.0", .executable = "notes.exe" }, &config_writer.writer);
    try tmp.dir.writeFile(io, .{ .sub_path = install_switch.staged ++ "/" ++ install_config.file_name, .data = config_writer.written() });
    try tmp.dir.writeFile(io, .{ .sub_path = install_switch.staged ++ "/" ++ launcher_in_image, .data = "launcher" });
    const header = testPeHeader(expected_machine);
    try tmp.dir.writeFile(io, .{ .sub_path = install_switch.staged ++ "/bin/notes.exe", .data = &header });

    const expected: Expected = .{ .bundle_id = "dev.example.notes", .name = "notes", .executable = "notes.exe", .version = "1.1.0" };
    try checkStaged(io, tmp.dir, expected);
    var other = expected;
    other.bundle_id = "dev.example.other";
    try std.testing.expectError(error.WrongApp, checkStaged(io, tmp.dir, other));
    other = expected;
    other.version = "1.2.0";
    try std.testing.expectError(error.WrongVersion, checkStaged(io, tmp.dir, other));
    other = expected;
    other.name = "notes2";
    try std.testing.expectError(error.WrongExecutable, checkStaged(io, tmp.dir, other));

    const foreign = testPeHeader(if (expected_machine == 0x8664) 0xaa64 else 0x8664);
    try tmp.dir.writeFile(io, .{ .sub_path = install_switch.staged ++ "/bin/notes.exe", .data = &foreign });
    try std.testing.expectError(error.WrongArchitecture, checkStaged(io, tmp.dir, expected));
    try tmp.dir.deleteFile(io, install_switch.staged ++ "/" ++ launcher_in_image);
    try std.testing.expectError(error.FileNotFound, checkStaged(io, tmp.dir, expected));
}
