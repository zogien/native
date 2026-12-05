//! `native package --target linux --appimage`: the Linux artifact
//! directory as one AppImage, for the architecture of its executable.
//!
//!   <name>-<version>-linux-<arch>.AppImage = type-2 runtime ++ squashfs(AppDir)
//!
//! The AppDir is a copy of the artifact directory plus what the AppImage
//! runtime and desktop integrations read at its root: `AppRun`, a
//! relative symbolic link to `bin/<executable>` (exec resolves it, so the
//! running executable is still `bin/<executable>` and finds `resources/`
//! beside `bin/`), `<bundle id>.desktop`, `app-icon.png`, and `.DirIcon`.
//! `mksquashfs` (squashfs-tools) builds the image, so an AppImage builds
//! on a Linux host. The runtime is the pinned AppImage type2-runtime
//! release, held to its size and SHA-256 whether it is downloaded or
//! handed in with `--appimage-runtime`. The AppImage is also the release
//! archive the updater downloads (src/updater/linux.zig).

const std = @import("std");
const builtin = @import("builtin");

/// The AppImage type2-runtime release every AppImage starts with.
pub const runtime_release = "20251108";
pub const runtime_base_url = "https://github.com/AppImage/type2-runtime/releases/download/" ++ runtime_release;

/// A runtime file and the size and SHA-256 it must have.
pub const Runtime = struct {
    /// The asset's file name in the release.
    name: []const u8,
    bytes: u64,
    /// Lowercase hex.
    sha256: *const [64]u8,
};

pub const Arch = enum {
    x86_64,
    aarch64,

    /// The pinned runtime for this architecture.
    pub fn runtime(self: Arch) Runtime {
        return switch (self) {
            .x86_64 => .{ .name = "runtime-x86_64", .bytes = 944632, .sha256 = "2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d" },
            .aarch64 => .{ .name = "runtime-aarch64", .bytes = 936456, .sha256 = "00cbdfcf917cc6c0ff6d3347d59e0ca1f7f45a6df1a428a0d6d8a78664d87444" },
        };
    }
};

/// The architecture a 64-bit little-endian ELF executable is built for,
/// or null for anything else.
pub fn executableArch(header: []const u8) ?Arch {
    if (header.len < 20 or !std.mem.eql(u8, header[0..4], "\x7fELF")) return null;
    if (header[4] != 2 or header[5] != 1) return null;
    return switch (std.mem.readInt(u16, header[18..20], .little)) {
        62 => .x86_64,
        183 => .aarch64,
        else => null,
    };
}

pub fn executableArchAtPath(io: std.Io, path: []const u8) !Arch {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buffer: [64]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var header: [20]u8 = undefined;
    reader.interface.readSliceAll(&header) catch return error.UnsupportedAppImageExecutable;
    return executableArch(&header) orelse error.UnsupportedAppImageExecutable;
}

/// `<name>-<version>-linux-<arch>.AppImage`.
pub fn fileName(allocator: std.mem.Allocator, name: []const u8, version: []const u8, arch: Arch) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}-{s}-linux-{s}.AppImage", .{ name, version, @tagName(arch) });
}

pub fn runtimeMatches(bytes: []const u8, runtime: Runtime) bool {
    if (bytes.len != runtime.bytes) return false;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const actual = std.fmt.bytesToHex(digest, .lower);
    return std.mem.eql(u8, &actual, runtime.sha256);
}

/// The runtime file at `path`, when it is `runtime`.
pub fn readRuntime(allocator: std.mem.Allocator, io: std.Io, path: []const u8, runtime: Runtime) ![]u8 {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(runtime.bytes + 1)) catch |err| switch (err) {
        error.StreamTooLong => return error.AppImageRuntimeMismatch,
        else => |other| return other,
    };
    errdefer allocator.free(bytes);
    if (!runtimeMatches(bytes, runtime)) return error.AppImageRuntimeMismatch;
    return bytes;
}

/// The runtime's bytes: `local_path` when given, else the copy in the
/// user's cache, downloaded on first use. Either is held to `runtime`.
pub fn resolveRuntime(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_map: ?*std.process.Environ.Map,
    runtime: Runtime,
    local_path: ?[]const u8,
) ![]u8 {
    if (local_path) |path| {
        return readRuntime(allocator, io, path, runtime) catch |err| {
            switch (err) {
                error.AppImageRuntimeMismatch => std.debug.print("error: {s} is not the AppImage runtime this SDK pins ({s} from type2-runtime {s}: {d} bytes, SHA-256 {s})\n", .{ path, runtime.name, runtime_release, runtime.bytes, runtime.sha256 }),
                else => std.debug.print("error: cannot read the AppImage runtime {s} ({s})\n", .{ path, @errorName(err) }),
            }
            return err;
        };
    }
    const cache = try cacheDir(allocator, env_map);
    defer allocator.free(cache);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, cache);
    const path = try std.fs.path.join(allocator, &.{ cache, runtime.name });
    defer allocator.free(path);
    if (readRuntime(allocator, io, path, runtime)) |bytes| return bytes else |_| {}

    const part = try std.fmt.allocPrint(allocator, "{s}.part", .{path});
    defer allocator.free(part);
    const url = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ runtime_base_url, runtime.name });
    defer allocator.free(url);
    defer cwd.deleteFile(io, part) catch {};
    std.debug.print("downloading the AppImage runtime {s} ({s})\n", .{ url, runtime_release });
    download(io, part, url) catch |err| {
        std.debug.print("error: could not download {s}; pass --appimage-runtime <path> with that file instead\n", .{url});
        return err;
    };
    const bytes = readRuntime(allocator, io, part, runtime) catch |err| {
        std.debug.print("error: {s} did not match the pinned size and SHA-256; nothing was cached\n", .{url});
        return err;
    };
    errdefer allocator.free(bytes);
    try cwd.rename(part, cwd, path, io);
    return bytes;
}

/// Where downloaded runtimes are kept, per release, beside the CEF cache
/// (`native cef install`).
pub fn cacheDir(allocator: std.mem.Allocator, env_map: ?*std.process.Environ.Map) ![]const u8 {
    if (env_map) |map| {
        if (map.get("XDG_CACHE_HOME")) |root| return std.fs.path.join(allocator, &.{ root, "native", "appimage-runtime", runtime_release });
        if (map.get("HOME")) |home| return std.fs.path.join(allocator, &.{ home, ".cache", "native", "appimage-runtime", runtime_release });
    }
    return std.fs.path.join(allocator, &.{ ".zig-cache", "native-sdk-appimage-runtime", runtime_release });
}

fn download(io: std.Io, output_path: []const u8, url: []const u8) !void {
    var child = std.process.spawn(io, .{
        .argv = &.{ "curl", "--fail", "--location", "--silent", "--show-error", "--output", output_path, url },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .inherit,
    }) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print("error: downloading the AppImage runtime needs curl on PATH\n", .{});
            return error.CurlNotFound;
        },
        else => |other| return other,
    };
    switch (try child.wait(io)) {
        .exited => |code| if (code == 0) return,
        else => {},
    }
    return error.DownloadFailed;
}

pub const Options = struct {
    /// The Linux artifact directory (`native package --target linux`).
    artifact_dir: []const u8,
    bundle_id: []const u8,
    /// The executable's name in the artifact's `bin/`.
    executable: []const u8,
    /// A square PNG, ideally 256 pixels.
    icon_png: []const u8,
    /// The runtime's bytes, already held to the pin (`resolveRuntime`).
    runtime: []const u8,
    output_path: []const u8,
};

/// Builds the AppImage at `options.output_path`. The AppDir and the
/// squashfs are built beside it and removed afterwards.
pub fn create(allocator: std.mem.Allocator, io: std.Io, options: Options) !void {
    const parent = std.fs.path.dirname(options.output_path) orelse ".";
    const base = std.fs.path.basename(options.output_path);
    const appdir_name = try std.fmt.allocPrint(allocator, ".{s}.AppDir", .{base});
    defer allocator.free(appdir_name);
    const appdir = try std.fs.path.join(allocator, &.{ parent, appdir_name });
    defer allocator.free(appdir);
    const squashfs_name = try std.fmt.allocPrint(allocator, ".{s}.squashfs", .{base});
    defer allocator.free(squashfs_name);
    const squashfs = try std.fs.path.join(allocator, &.{ parent, squashfs_name });
    defer allocator.free(squashfs);
    const cwd = std.Io.Dir.cwd();
    defer cwd.deleteTree(io, appdir) catch {};
    defer cwd.deleteFile(io, squashfs) catch {};
    cwd.deleteFile(io, squashfs) catch {};

    try writeAppDir(allocator, io, .{
        .artifact_dir = options.artifact_dir,
        .appdir = appdir,
        .bundle_id = options.bundle_id,
        .executable = options.executable,
        .icon_png = options.icon_png,
    });
    try makeSquashfs(io, appdir, squashfs);
    try assemble(io, options.runtime, squashfs, options.output_path);
}

pub const AppDirOptions = struct {
    artifact_dir: []const u8,
    appdir: []const u8,
    bundle_id: []const u8,
    executable: []const u8,
    icon_png: []const u8,
};

/// The AppDir: the artifact directory, plus `AppRun`, the desktop entry
/// (with its `Categories`, which AppImage validators require), and the
/// icon at the root.
pub fn writeAppDir(allocator: std.mem.Allocator, io: std.Io, options: AppDirOptions) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(io, options.appdir);
    try copyTree(allocator, io, options.artifact_dir, options.appdir);
    var appdir = try cwd.openDir(io, options.appdir, .{});
    defer appdir.close(io);

    const binary = try std.fmt.allocPrint(allocator, "bin/{s}", .{options.executable});
    defer allocator.free(binary);
    appdir.access(io, binary, .{}) catch {
        std.debug.print("error: the Linux artifact has no {s}; an AppImage needs the app executable (pass --binary)\n", .{binary});
        return error.MissingBinary;
    };
    try makeExecutable(appdir, io, binary);
    try appdir.symLink(io, binary, "AppRun", .{});

    const entry_source = try std.fmt.allocPrint(allocator, "share/applications/{s}.desktop", .{options.bundle_id});
    defer allocator.free(entry_source);
    const entry = try appdir.readFileAlloc(io, entry_source, allocator, .limited(1024 * 1024));
    defer allocator.free(entry);
    const entry_name = try std.fmt.allocPrint(allocator, "{s}.desktop", .{options.bundle_id});
    defer allocator.free(entry_name);
    try appdir.writeFile(io, .{ .sub_path = entry_name, .data = entry });

    try appdir.writeFile(io, .{ .sub_path = "app-icon.png", .data = options.icon_png });
    try appdir.symLink(io, "app-icon.png", ".DirIcon", .{});
}

fn copyTree(allocator: std.mem.Allocator, io: std.Io, source_path: []const u8, dest_path: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var source = try cwd.openDir(io, source_path, .{ .iterate = true });
    defer source.close(io);
    try cwd.createDirPath(io, dest_path);
    var dest = try cwd.openDir(io, dest_path, .{});
    defer dest.close(io);
    var walker = try source.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => try dest.createDirPath(io, entry.path),
            .file => try std.Io.Dir.copyFile(source, entry.path, dest, entry.path, io, .{ .make_path = true, .replace = true }),
            .sym_link => {
                var target_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const length = try source.readLink(io, entry.path, &target_buffer);
                try dest.symLink(io, target_buffer[0..length], entry.path, .{});
            },
            else => {},
        }
    }
}

fn makeExecutable(dir: std.Io.Dir, io: std.Io, sub_path: []const u8) !void {
    if (comptime !std.Io.File.Permissions.has_executable_bit) return;
    var file = try dir.openFile(io, sub_path, .{});
    defer file.close(io);
    const mode = (try file.stat(io)).permissions.toMode();
    try file.setPermissions(io, .fromMode(mode | ((mode & 0o444) >> 2)));
}

/// Whether `mksquashfs` runs from PATH.
pub fn mksquashfsAvailable(io: std.Io) bool {
    var child = std.process.spawn(io, .{
        .argv = &.{ "mksquashfs", "-version" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    _ = child.wait(io) catch return false;
    return true;
}

fn makeSquashfs(io: std.Io, appdir: []const u8, output_path: []const u8) !void {
    var child = std.process.spawn(io, .{
        .argv = &.{ "mksquashfs", appdir, output_path, "-root-owned", "-noappend", "-comp", "zstd", "-quiet", "-no-progress" },
        .stdin = .ignore,
        // Never this process's stdout: under `zig build test` it carries
        // the test runner's protocol, and a progress bar written there
        // stalls the run. Errors still reach stderr.
        .stdout = .ignore,
        .stderr = .inherit,
    }) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print("error: building an AppImage needs mksquashfs on PATH; install squashfs-tools (for example `sudo apt install squashfs-tools`)\n", .{});
            return error.MksquashfsNotFound;
        },
        else => |other| return other,
    };
    switch (try child.wait(io)) {
        .exited => |code| if (code == 0) return,
        else => {},
    }
    std.debug.print("error: mksquashfs could not build the AppImage's file system from {s}\n", .{appdir});
    return error.MksquashfsFailed;
}

/// Writes the runtime followed by the squashfs image, executable by
/// everyone: the runtime finds the image at the end of its own ELF file.
pub fn assemble(io: std.Io, runtime: []const u8, squashfs_path: []const u8, output_path: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var squashfs = try cwd.openFile(io, squashfs_path, .{});
    var squashfs_buffer: [64 * 1024]u8 = undefined;
    var reader = squashfs.reader(io, &squashfs_buffer);
    defer reader.file.close(io);
    const permissions: std.Io.File.Permissions = if (comptime std.Io.File.Permissions.has_executable_bit) .fromMode(0o755) else .default_file;
    var atomic = try cwd.createFileAtomic(io, output_path, .{ .permissions = permissions, .make_path = true, .replace = true });
    defer atomic.deinit(io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = atomic.file.writer(io, &buffer);
    writer.interface.writeAll(runtime) catch return writer.err.?;
    _ = writer.interface.sendFileAll(&reader, .unlimited) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        error.WriteFailed => return writer.err.?,
    };
    try writer.flush();
    try atomic.replace(io);
}

// ---------------------------------------------------------------------------
// Tests

/// A runtime pin for `bytes`, as a test hands in its own runtime.
fn testRuntime(bytes: []const u8, sha256: *[64]u8) Runtime {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    sha256.* = std.fmt.bytesToHex(digest, .lower);
    return .{ .name = "runtime-test", .bytes = bytes.len, .sha256 = sha256 };
}

fn testElf(machine: u16) [64]u8 {
    var bytes = [_]u8{0} ** 64;
    @memcpy(bytes[0..4], "\x7fELF");
    bytes[4] = 2;
    bytes[5] = 1;
    std.mem.writeInt(u16, bytes[18..20], machine, .little);
    return bytes;
}

test "AppImages are named and built for the executable's architecture" {
    const allocator = std.testing.allocator;
    const name = try fileName(allocator, "demo", "1.2.3", .x86_64);
    defer allocator.free(name);
    try std.testing.expectEqualStrings("demo-1.2.3-linux-x86_64.AppImage", name);
    try std.testing.expectEqual(Arch.x86_64, executableArch(&testElf(62)).?);
    try std.testing.expectEqual(Arch.aarch64, executableArch(&testElf(183)).?);
    try std.testing.expectEqual(@as(?Arch, null), executableArch(&testElf(40)));
    var pe = testElf(62);
    pe[0] = 'M';
    try std.testing.expectEqual(@as(?Arch, null), executableArch(&pe));
    try std.testing.expectEqual(@as(u64, 944632), Arch.x86_64.runtime().bytes);
    try std.testing.expectEqualStrings("runtime-aarch64", Arch.aarch64.runtime().name);
}

test "the AppImage is the runtime followed by the squashfs image, and only the pinned runtime is used" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);

    const fake_runtime = "\x7fELF fake type-2 runtime";
    try tmp.dir.writeFile(io, .{ .sub_path = "runtime", .data = fake_runtime });
    try tmp.dir.writeFile(io, .{ .sub_path = "image.squashfs", .data = "hsqs fake squashfs image" });
    const runtime_path = try std.fmt.allocPrint(allocator, "{s}/runtime", .{root});
    defer allocator.free(runtime_path);
    var sha256: [64]u8 = undefined;
    const pin = testRuntime(fake_runtime, &sha256);

    const runtime = try resolveRuntime(allocator, io, null, pin, runtime_path);
    defer allocator.free(runtime);
    const squashfs_path = try std.fmt.allocPrint(allocator, "{s}/image.squashfs", .{root});
    defer allocator.free(squashfs_path);
    const output_path = try std.fmt.allocPrint(allocator, "{s}/out/demo-1.0.0-linux-x86_64.AppImage", .{root});
    defer allocator.free(output_path);
    try assemble(io, runtime, squashfs_path, output_path);
    const output = try std.Io.Dir.cwd().readFileAlloc(io, output_path, allocator, .unlimited);
    defer allocator.free(output);
    try std.testing.expectEqualStrings(fake_runtime ++ "hsqs fake squashfs image", output);
    if (comptime std.Io.File.Permissions.has_executable_bit) {
        const stat = try std.Io.Dir.cwd().statFile(io, output_path, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), stat.permissions.toMode() & 0o777);
    }

    // A runtime that is not the pinned one, by content or by size.
    var other_sha256: [64]u8 = undefined;
    const other = testRuntime("\x7fELF another runtime of a size", &other_sha256);
    try std.testing.expectError(error.AppImageRuntimeMismatch, resolveRuntime(allocator, io, null, other, runtime_path));
    var same_size_sha256: [64]u8 = undefined;
    const same_size = testRuntime("\x7fELF fake type-2 runtimX", &same_size_sha256);
    try std.testing.expectEqual(pin.bytes, same_size.bytes);
    try std.testing.expectError(error.AppImageRuntimeMismatch, resolveRuntime(allocator, io, null, same_size, runtime_path));
    // The real pin refuses the stand-in.
    try std.testing.expectError(error.AppImageRuntimeMismatch, resolveRuntime(allocator, io, null, Arch.x86_64.runtime(), runtime_path));
}

test "the runtime cache follows the user's cache directory" {
    const allocator = std.testing.allocator;
    var map: std.process.Environ.Map = .init(allocator);
    defer map.deinit();
    try map.put("HOME", "/home/demo");
    const home = try cacheDir(allocator, &map);
    defer allocator.free(home);
    const expected_home = try std.fs.path.join(allocator, &.{ "/home/demo", ".cache", "native", "appimage-runtime", "20251108" });
    defer allocator.free(expected_home);
    try std.testing.expectEqualStrings(expected_home, home);
    try map.put("XDG_CACHE_HOME", "/var/cache/demo");
    const xdg = try cacheDir(allocator, &map);
    defer allocator.free(xdg);
    const expected_xdg = try std.fs.path.join(allocator, &.{ "/var/cache/demo", "native", "appimage-runtime", "20251108" });
    defer allocator.free(expected_xdg);
    try std.testing.expectEqualStrings(expected_xdg, xdg);
}

/// A minimal Linux artifact directory, as `native package --target
/// linux` lays it out.
fn writeTestArtifact(io: std.Io, dir: std.Io.Dir) !void {
    try dir.createDirPath(io, "demo-linux/bin");
    const elf = testElf(62);
    try dir.writeFile(io, .{ .sub_path = "demo-linux/bin/demo", .data = &elf });
    try dir.createDirPath(io, "demo-linux/resources/assets");
    try dir.writeFile(io, .{ .sub_path = "demo-linux/resources/assets/hello.txt", .data = "hello" });
    try dir.createDirPath(io, "demo-linux/share/applications");
    try dir.writeFile(io, .{ .sub_path = "demo-linux/share/applications/dev.example.demo.desktop", .data = "[Desktop Entry]\nType=Application\nName=Demo\nExec=demo\nIcon=app-icon\nCategories=Utility;\n" });
}

test "the AppDir adds AppRun, the desktop entry and the icon to the artifact" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    try writeTestArtifact(io, tmp.dir);
    const artifact = try std.fmt.allocPrint(allocator, "{s}/demo-linux", .{root});
    defer allocator.free(artifact);
    const appdir_path = try std.fmt.allocPrint(allocator, "{s}/Demo.AppDir", .{root});
    defer allocator.free(appdir_path);

    writeAppDir(allocator, io, .{
        .artifact_dir = artifact,
        .appdir = appdir_path,
        .bundle_id = "dev.example.demo",
        .executable = "demo",
        .icon_png = "png bytes",
    }) catch |err| switch (err) {
        // Creating links needs a privilege Windows grants only some accounts.
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    var appdir = try tmp.dir.openDir(io, "Demo.AppDir", .{});
    defer appdir.close(io);
    var link_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("bin/demo", link_buffer[0..try appdir.readLink(io, "AppRun", &link_buffer)]);
    try std.testing.expectEqualStrings("app-icon.png", link_buffer[0..try appdir.readLink(io, ".DirIcon", &link_buffer)]);
    var text_buffer: [256]u8 = undefined;
    const entry = try appdir.readFile(io, "dev.example.demo.desktop", &text_buffer);
    try std.testing.expect(std.mem.indexOf(u8, entry, "\nCategories=Utility;\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, entry, "\nExec=demo\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, entry, "\nIcon=app-icon\n") != null);
    try std.testing.expectEqualStrings("png bytes", try appdir.readFile(io, "app-icon.png", &text_buffer));
    try std.testing.expectEqualStrings("hello", try appdir.readFile(io, "resources/assets/hello.txt", &text_buffer));
    if (comptime std.Io.File.Permissions.has_executable_bit) {
        const stat = try appdir.statFile(io, "bin/demo", .{});
        try std.testing.expect(stat.permissions.toMode() & 0o111 != 0);
    }

    // No executable, no AppImage.
    try tmp.dir.deleteFile(io, "demo-linux/bin/demo");
    try std.testing.expectError(error.MissingBinary, writeAppDir(allocator, io, .{
        .artifact_dir = artifact,
        .appdir = appdir_path,
        .bundle_id = "dev.example.demo",
        .executable = "demo",
        .icon_png = "png bytes",
    }));
}

test "an AppImage builds with mksquashfs on a Linux host" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!mksquashfsAvailable(io)) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    try writeTestArtifact(io, tmp.dir);
    const artifact = try std.fmt.allocPrint(allocator, "{s}/demo-linux", .{root});
    defer allocator.free(artifact);
    const output_path = try std.fmt.allocPrint(allocator, "{s}/demo-1.0.0-linux-x86_64.AppImage", .{root});
    defer allocator.free(output_path);
    const runtime = "\x7fELF fake type-2 runtime";
    try create(allocator, io, .{
        .artifact_dir = artifact,
        .bundle_id = "dev.example.demo",
        .executable = "demo",
        .icon_png = "png bytes",
        .runtime = runtime,
        .output_path = output_path,
    });
    const output = try std.Io.Dir.cwd().readFileAlloc(io, output_path, allocator, .unlimited);
    defer allocator.free(output);
    try std.testing.expect(std.mem.startsWith(u8, output, runtime));
    // The squashfs superblock follows the runtime.
    try std.testing.expectEqualStrings("hsqs", output[runtime.len..][0..4]);
    // Nothing is left beside it but the artifact and the AppImage.
    var entries = tmp.dir.iterate();
    var count: usize = 0;
    while (try entries.next(io)) |_| count += 1;
    try std.testing.expectEqual(@as(usize, 2), count);
}
