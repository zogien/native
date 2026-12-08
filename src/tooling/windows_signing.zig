//! Signs a Windows package's executables with the manifest's
//! `signing.windows.command`, or the earlier `installer.sign_command`.
//!
//! Packaging signs the app right after it stages the artifact directory,
//! before it builds anything from it. The portable ZIP (`--archive`), the
//! update archive and the installer then all carry the same signed files;
//! electron-builder and Tauri sign at the same point. The install image's
//! launcher is signed when it is written (windows_installer.zig), and
//! makensis signs the installer and its uninstaller (windows_nsis.zig).

const std = @import("std");
const manifest_tool = @import("manifest.zig");
const windows_nsis = @import("windows_nsis.zig");

pub const Options = struct {
    /// The Windows artifact directory `native package` just staged.
    artifact_dir: []const u8,
    metadata: manifest_tool.Metadata,
    /// The app executable's file name in `bin\`.
    executable: []const u8,
    /// The package the artifact is for, which picks its `external_bin`
    /// entries.
    target: manifest_tool.PackageFileTarget,
    /// The manifest's folder, where the command runs.
    project_dir: []const u8 = ".",
    no_sign: bool = false,
};

/// The command that signs one file, or null when this package is not
/// signed.
pub fn command(metadata: manifest_tool.Metadata, no_sign: bool) ?[]const u8 {
    return if (no_sign) null else metadata.windowsSignCommand();
}

/// The command's words (windows_nsis.parseSignCommand).
pub fn parse(allocator: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    return windows_nsis.parseSignCommand(allocator, text) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidSignCommand => {
            std.debug.print("error: {s}\n", .{manifest_tool.signing_settings_message});
            return error.InvalidSignCommand;
        },
    };
}

/// Signs the staged app executable, its service executable and each
/// `external_bin` the artifact holds. An executable that already embeds
/// a signature, such as a vendor's tool, keeps it, as Tauri keeps a
/// signed sidecar's.
pub fn signArtifact(allocator: std.mem.Allocator, io: std.Io, options: Options) !void {
    const text = command(options.metadata, options.no_sign) orelse return;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const words = try parse(arena, text);
    var artifact = try std.Io.Dir.cwd().openDir(io, options.artifact_dir, .{});
    defer artifact.close(io);

    const services = try std.fmt.allocPrint(arena, "{s}_services.exe", .{options.metadata.name});
    var files: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ options.executable, services }) |name| {
        const relative = try std.fs.path.join(arena, &.{ "bin", name });
        artifact.access(io, relative, .{}) catch continue;
        try files.append(arena, relative);
    }
    for (options.metadata.external_bin) |bin| {
        if (!options.target.matches(bin.platforms)) continue;
        const relative = try std.fs.path.join(arena, &.{ "bin", bin.destination() });
        if (try hasSignature(io, artifact, relative)) {
            std.debug.print("note: {s} is already signed; packaging keeps that signature and does not sign it again\n", .{relative});
            continue;
        }
        try files.append(arena, relative);
    }
    try signFiles(arena, io, words, options.artifact_dir, options.project_dir, files.items);
}

/// Runs the command on each file, given relative to `dir`, in
/// `project_dir`. The first failure stops.
pub fn signFiles(arena: std.mem.Allocator, io: std.Io, words: []const []const u8, dir: []const u8, project_dir: []const u8, files: []const []const u8) !void {
    const cwd = try std.process.currentPathAlloc(io, arena);
    const base = try std.fs.path.resolve(arena, &.{ cwd, dir });
    const project = try std.fs.path.resolve(arena, &.{ cwd, project_dir });
    for (files) |relative| {
        const file = try std.fs.path.join(arena, &.{ base, relative });
        try run(io, try windows_nsis.signArgv(arena, words, file), project, file);
    }
}

/// Runs one sign command without a shell, in the manifest's folder. Its
/// stdout is dropped (it may be a build runner's protocol pipe); its
/// stderr is the user's.
fn run(io: std.Io, argv: []const []const u8, cwd: []const u8, file: []const u8) !void {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .inherit,
    }) catch |err| {
        std.debug.print("error: the sign command could not run {s} ({t})\n", .{ argv[0], err });
        return error.SignCommandFailed;
    };
    switch (try child.wait(io)) {
        .exited => |code| if (code == 0) return,
        else => {},
    }
    std.debug.print("error: the sign command failed for {s}\n", .{file});
    return error.SignCommandFailed;
}

/// Whether a file is a PE image with an embedded Authenticode signature,
/// read from its headers alone.
pub fn hasSignature(io: std.Io, dir: std.Io.Dir, sub_path: []const u8) !bool {
    var file = try dir.openFile(io, sub_path, .{});
    defer file.close(io);
    var read_buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buffer);
    var headers: [4096]u8 = undefined;
    const len = try reader.interface.readSliceShort(&headers);
    return peHasSignature(headers[0..len]);
}

/// A PE's certificate table (data directory 4) holds its Authenticode
/// signature; a file that is not a PE, or whose headers lie past the
/// bytes given, counts as unsigned.
fn peHasSignature(bytes: []const u8) bool {
    if (bytes.len < 0x40 or bytes[0] != 'M' or bytes[1] != 'Z') return false;
    const pe: usize = std.mem.readInt(u32, bytes[0x3c..0x40], .little);
    if (pe > bytes.len - 4 or !std.mem.eql(u8, bytes[pe..][0..4], "PE\x00\x00")) return false;
    // The optional header follows the signature and the 20-byte COFF
    // header; PE32 and PE32+ place the directory count and the
    // directories at different offsets.
    const optional = pe + 24;
    if (optional + 2 > bytes.len) return false;
    const count_at: usize, const directories_at: usize = switch (std.mem.readInt(u16, bytes[optional..][0..2], .little)) {
        0x10b => .{ 92, 96 },
        0x20b => .{ 108, 112 },
        else => return false,
    };
    const certificates = optional + directories_at + 4 * 8;
    if (certificates + 8 > bytes.len) return false;
    if (std.mem.readInt(u32, bytes[optional + count_at ..][0..4], .little) <= 4) return false;
    const offset = std.mem.readInt(u32, bytes[certificates..][0..4], .little);
    const size = std.mem.readInt(u32, bytes[certificates + 4 ..][0..4], .little);
    return offset != 0 and size != 0;
}

/// Headers of a minimal PE32+ image whose certificate table is `offset`
/// and `size`.
fn testPe(offset: u32, size: u32) [0x200]u8 {
    var bytes = std.mem.zeroes([0x200]u8);
    bytes[0] = 'M';
    bytes[1] = 'Z';
    std.mem.writeInt(u32, bytes[0x3c..0x40], 0x80, .little);
    @memcpy(bytes[0x80..0x84], "PE\x00\x00");
    std.mem.writeInt(u16, bytes[0x84..0x86], 0x8664, .little);
    const optional = 0x80 + 24;
    std.mem.writeInt(u16, bytes[optional..][0..2], 0x20b, .little);
    std.mem.writeInt(u32, bytes[optional + 108 ..][0..4], 16, .little);
    std.mem.writeInt(u32, bytes[optional + 112 + 32 ..][0..4], offset, .little);
    std.mem.writeInt(u32, bytes[optional + 112 + 36 ..][0..4], size, .little);
    return bytes;
}

test "a PE counts as signed only when its certificate table is filled" {
    const signed = testPe(0x400, 0x1a8);
    try std.testing.expect(peHasSignature(&signed));
    const unsigned = testPe(0, 0);
    try std.testing.expect(!peHasSignature(&unsigned));
    const empty_table = testPe(0x400, 0);
    try std.testing.expect(!peHasSignature(&empty_table));

    // PE32 keeps the directories 16 bytes earlier.
    var pe32 = std.mem.zeroes([0x200]u8);
    @memcpy(pe32[0..0x80], signed[0..0x80]);
    @memcpy(pe32[0x80..0x86], signed[0x80..0x86]);
    std.mem.writeInt(u16, pe32[0x98..0x9a], 0x10b, .little);
    std.mem.writeInt(u32, pe32[0x98 + 92 ..][0..4], 16, .little);
    std.mem.writeInt(u32, pe32[0x98 + 96 + 32 ..][0..4], 0x400, .little);
    std.mem.writeInt(u32, pe32[0x98 + 96 + 36 ..][0..4], 0x1a8, .little);
    try std.testing.expect(peHasSignature(&pe32));

    // Too few directories, headers past the bytes read, or no PE at all.
    var few = signed;
    std.mem.writeInt(u32, few[0x98 + 108 ..][0..4], 4, .little);
    try std.testing.expect(!peHasSignature(&few));
    try std.testing.expect(!peHasSignature(signed[0..0x100]));
    var far = signed;
    std.mem.writeInt(u32, far[0x3c..0x40], 0xffff_fff0, .little);
    try std.testing.expect(!peHasSignature(&far));
    try std.testing.expect(!peHasSignature("#!/bin/sh\necho tool\n"));
}

test "the sign command runs once on each staged executable, keeps an external program's own signature, and a failure stops" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-windows-signing";
    try cwd.deleteTree(io, root);
    defer cwd.deleteTree(io, root) catch {};
    try cwd.createDirPath(io, root ++ "/artifact/bin");
    try cwd.writeFile(io, .{ .sub_path = root ++ "/artifact/bin/notes.exe", .data = "app" });
    try cwd.writeFile(io, .{ .sub_path = root ++ "/artifact/bin/notes_services.exe", .data = "service" });
    try cwd.writeFile(io, .{ .sub_path = root ++ "/artifact/bin/search tool.exe", .data = "search" });
    try cwd.writeFile(io, .{ .sub_path = root ++ "/artifact/bin/helper.exe", .data = "helper" });
    const vendor = testPe(0x200, 0x10);
    try cwd.writeFile(io, .{ .sub_path = root ++ "/artifact/bin/vendor.exe", .data = &vendor });

    const windows = @import("builtin").os.tag == .windows;
    try cwd.writeFile(io, .{
        .sub_path = if (windows) root ++ "/sign.cmd" else root ++ "/sign.sh",
        .data = if (windows)
            "@if not exist \"%~1\" exit /b 1\r\n@if exist reject if /i \"%~nx1\"==\"helper.exe\" exit /b 1\r\n@echo %~nx1>>signed.txt\r\n"
        else
            \\test -f "$1" || exit 1
            \\name=$(basename "$1")
            \\if test -f reject && test "$name" = helper.exe; then exit 1; fi
            \\echo "$name" >> signed.txt
        ,
    });
    const linux_only = [_][]const u8{"linux"};
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.notes",
        .name = "notes",
        .version = "1.2.3",
        .external_bin = &.{
            .{ .path = "vendor/search.exe", .name = "search tool.exe" },
            .{ .path = "vendor/helper.exe" },
            .{ .path = "vendor/vendor.exe" },
            // Not staged for Windows, so never opened.
            .{ .path = "vendor/linux-tool", .platforms = &linux_only },
        },
        .windows_sign_command = if (windows) "cmd.exe /d /c .\\sign.cmd %1" else "sh sign.sh %1",
    };
    var options: Options = .{
        .artifact_dir = root ++ "/artifact",
        .project_dir = root,
        .metadata = metadata,
        .executable = "notes.exe",
        .target = .{ .platform = .windows },
        .no_sign = true,
    };
    try signArtifact(allocator, io, options);
    try std.testing.expectError(error.FileNotFound, cwd.access(io, root ++ "/signed.txt", .{}));
    options.no_sign = false;
    try signArtifact(allocator, io, options);
    const log = try cwd.readFileAlloc(io, root ++ "/signed.txt", allocator, .unlimited);
    defer allocator.free(log);
    var signed = std.mem.tokenizeAny(u8, log, "\r\n");
    for ([_][]const u8{ "notes.exe", "notes_services.exe", "search tool.exe", "helper.exe" }) |expected| {
        try std.testing.expectEqualStrings(expected, signed.next() orelse return error.MissingSignCommand);
    }
    try std.testing.expect(signed.next() == null);

    // The earlier spelling signs the same files.
    options.metadata.windows_sign_command = null;
    options.metadata.installer.sign_command = metadata.windows_sign_command;
    try cwd.deleteFile(io, root ++ "/signed.txt");
    try signArtifact(allocator, io, options);
    try cwd.access(io, root ++ "/signed.txt", .{});

    try cwd.writeFile(io, .{ .sub_path = root ++ "/reject", .data = "" });
    try std.testing.expectError(error.SignCommandFailed, signArtifact(allocator, io, options));
}
