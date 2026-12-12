//! `native package --target windows --installer` and `--update-archive`:
//! the install image and what is built from it.
//!
//! The artifact directory becomes the install image: it gains
//! `native-install.json` (the install configuration) and
//! `native-launcher.exe` (the launcher the installer copies to the stable
//! `<root>\<name>.exe`), signed with the manifest's Windows sign command
//! like the app's executables were when the directory was staged
//! (windows_signing.zig). The update archive is a ZIP of the image; the
//! installer is an NSIS program that installs it (windows_nsis.zig). Both
//! carry the same image, which records no scope, so one update archive
//! serves installations for the current user and for all users.

const std = @import("std");
const manifest_tool = @import("manifest.zig");
const package = @import("package.zig");
const windows_nsis = @import("windows_nsis.zig");
const zip_writer = @import("zip_writer.zig");
const windows_signing = @import("windows_signing.zig");
const install_config = @import("windows_install_config");

pub const launcher_file_in_image = windows_nsis.launcher_file_in_image;
pub const launcher_x86_64 = @embedFile("windows_launcher_x86_64");
pub const launcher_aarch64 = @embedFile("windows_launcher_aarch64");

/// `--install-scope`: who the installer installs for, replacing the
/// manifest's `install_mode`.
pub const Scope = install_config.Scope;

pub const Arch = enum {
    x86_64,
    aarch64,

    pub fn launcher(self: Arch) []const u8 {
        return switch (self) {
            .x86_64 => launcher_x86_64,
            .aarch64 => launcher_aarch64,
        };
    }
};

pub const Options = struct {
    /// The Windows artifact directory `native package` just staged.
    artifact_dir: []const u8,
    metadata: manifest_tool.Metadata,
    /// The app executable's file name in `bin\`.
    executable: []const u8,
    arch: Arch,
    output_path: []const u8,
    /// The installer's scope when `--install-scope` was given.
    scope: ?Scope = null,
    /// The manifest's folder: the license and hooks are relative to it,
    /// and sign commands run in it.
    project_dir: []const u8 = ".",
    /// The makensis that compiles the installer (windows_nsis.find).
    makensis: []const u8 = "makensis",
    /// The package ships the WebView2 layer, so the installer makes sure
    /// the runtime is there (unless the manifest says `skip`).
    webview2_layer: bool = false,
    no_sign: bool = false,

    fn signCommand(self: Options) ?[]const u8 {
        return windows_signing.command(self.metadata, self.no_sign);
    }
};

/// The installer's file name: `<name>-<version>-windows-<arch>-setup.exe`.
pub fn setupFileName(allocator: std.mem.Allocator, metadata: manifest_tool.Metadata, arch: Arch) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}-{s}-windows-{s}-setup.exe", .{ metadata.name, metadata.version, @tagName(arch) });
}

/// The update archive's file name: `<name>-<version>-windows-<arch>-update.zip`.
pub fn updateArchiveFileName(allocator: std.mem.Allocator, metadata: manifest_tool.Metadata, arch: Arch) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}-{s}-windows-{s}-update.zip", .{ metadata.name, metadata.version, @tagName(arch) });
}

/// Turns the artifact directory, whose executables are already signed,
/// into the install image: writes the install configuration and the
/// launcher, and signs the launcher. Runs once, before the update archive
/// and the installer are built from the image.
pub fn prepareImage(allocator: std.mem.Allocator, io: std.Io, options: Options) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var artifact = try std.Io.Dir.cwd().openDir(io, options.artifact_dir, .{});
    defer artifact.close(io);
    const has_icon = if (artifact.access(io, "app-icon.ico", .{})) |_| true else |_| false;
    const config = try installConfig(arena, options.metadata, options.executable, has_icon);
    try install_config.validate(config);

    var config_writer: std.Io.Writer.Allocating = .init(arena);
    try install_config.write(config, &config_writer.writer);
    try artifact.writeFile(io, .{ .sub_path = install_config.file_name, .data = config_writer.written() });
    try artifact.writeFile(io, .{ .sub_path = launcher_file_in_image, .data = options.arch.launcher() });

    const command = options.signCommand() orelse return;
    const words = try windows_signing.parse(arena, command);
    try windows_signing.signFiles(arena, io, words, options.artifact_dir, options.project_dir, &.{launcher_file_in_image});
}

/// The ZIP of the install image the updater downloads, signed into a feed
/// by `native update sign`. The image is prepared (prepareImage).
pub fn createUpdateArchive(allocator: std.mem.Allocator, io: std.Io, options: Options) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const collected = try zip_writer.collectDirectory(arena, io, options.artifact_dir);
    var image: std.ArrayList(zip_writer.Entry) = .empty;
    for (collected) |entry| {
        // The portable artifact's registration script points at bin\; an
        // installed app registers through the installer instead.
        if (std.mem.startsWith(u8, entry.name, "install/")) continue;
        try image.append(arena, entry);
    }
    var zip: std.Io.Writer.Allocating = .init(arena);
    try zip_writer.write(arena, &zip.writer, image.items);
    try writeAtomically(io, options.output_path, &.{zip.written()});
}

/// Builds the installer for the prepared image: writes the NSIS script
/// beside the output and compiles it. The script stays only when makensis
/// fails, for the error's line numbers.
pub fn createSetup(allocator: std.mem.Allocator, io: std.Io, options: Options) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const script = try nsisScript(arena, io, options);
    var text: std.Io.Writer.Allocating = .init(arena);
    windows_nsis.write(&text.writer, script) catch |err| switch (err) {
        error.InvalidInstallerPath => {
            std.debug.print("error: the Windows installer cannot be built from a path that holds $, a quote or a control character: makensis reads such paths differently - rename the folder or file ({s}, {s})\n", .{ script.image_dir, script.output_path });
            return err;
        },
        else => |other| return other,
    };
    const script_path = try std.fmt.allocPrint(arena, "{s}.nsi", .{script.output_path[0 .. script.output_path.len - std.fs.path.extension(script.output_path).len]});
    if (std.fs.path.dirname(script_path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = text.written() });
    const project_dir = try std.fs.path.resolve(arena, &.{ try std.process.currentPathAlloc(io, arena), options.project_dir });
    try windows_nsis.compile(arena, io, options.makensis, script_path, project_dir);
    std.Io.Dir.cwd().deleteFile(io, script_path) catch {};
}

/// The installer the manifest's `installer` object describes for the
/// prepared image, every path absolute.
pub fn nsisScript(arena: std.mem.Allocator, io: std.Io, options: Options) !windows_nsis.Script {
    const metadata = options.metadata;
    const installer = metadata.installer;
    const cwd = try std.process.currentPathAlloc(io, arena);
    const image_dir = try std.fs.path.resolve(arena, &.{ cwd, options.artifact_dir });
    const project_dir = try std.fs.path.resolve(arena, &.{ cwd, options.project_dir });
    const image = try windows_nsis.collectImage(arena, io, image_dir);
    var has_icon = false;
    for (image) |entry| {
        if (std.mem.eql(u8, entry.path, "app-icon.ico")) has_icon = true;
    }
    const config = try installConfig(arena, metadata, options.executable, has_icon);
    const folder_buffer = try arena.alloc(u8, install_config.max_text_bytes);
    const folder = try install_config.installFolderName(folder_buffer, config.display_name, config.bundle_id);

    const tags = installer.languageTags();
    const languages = try arena.alloc(*const windows_nsis.Language, tags.len);
    for (tags, languages) |tag, *language| language.* = windows_nsis.findLanguage(tag) orelse return error.InvalidInstallerLanguages;
    const install_mode: windows_nsis.InstallMode = if (options.scope) |scope| switch (scope) {
        .user => .current_user,
        .machine => .per_machine,
    } else try installer.installMode();
    const webview2: ?windows_nsis.Script.WebView2 = if (options.webview2_layer and try installer.webView2Mode() == .download_bootstrapper)
        .{ .min_version = installer.webview2_min_version }
    else
        null;

    return .{
        .bundle_id = config.bundle_id,
        .name = config.name,
        .display_name = config.display_name,
        .version = config.version,
        .publisher = config.publisher,
        .folder_name = folder,
        .arch = switch (options.arch) {
            .x86_64 => .x86_64,
            .aarch64 => .aarch64,
        },
        .image_dir = image_dir,
        .image = image,
        .icon = if (has_icon) config.icon else null,
        .registry = config.registry,
        .registry_cleanup = config.registry_cleanup,
        .output_path = try std.fs.path.resolve(arena, &.{ cwd, options.output_path }),
        .install_mode = install_mode,
        .allow_change_directory = installer.allow_change_directory,
        .license = if (installer.license) |path| try std.fs.path.resolve(arena, &.{ project_dir, path }) else null,
        .hooks = if (installer.hooks) |path| try std.fs.path.resolve(arena, &.{ project_dir, path }) else null,
        .languages = languages,
        .desktop_shortcut = installer.desktop_shortcut,
        .run_after_finish = installer.run_after_finish,
        .webview2 = webview2,
        .sign_command = if (options.signCommand()) |command| try windows_nsis.parseSignCommand(arena, command) else null,
    };
}

fn writeAtomically(io: std.Io, path: []const u8, parts: []const []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    var atomic = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer atomic.deinit(io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = atomic.file.writer(io, &buffer);
    for (parts) |part| try writer.interface.writeAll(part);
    try writer.interface.flush();
    try atomic.replace(io);
}

/// The install configuration for an app: its identity and publisher,
/// executable and icon, the Software\Classes values its file associations and URL
/// schemes need, pointing at the installed launcher so a pending version
/// switch also applies when a document or link opens the app, and the
/// update keys its manifest trusts.
pub fn installConfig(allocator: std.mem.Allocator, metadata: manifest_tool.Metadata, executable: []const u8, has_icon: bool) !install_config.InstallConfig {
    var registry: std.ArrayList(install_config.RegistryValue) = .empty;
    var cleanup: std.ArrayList(install_config.RegistryCleanup) = .empty;
    const open_command = "\"" ++ install_config.launcher_placeholder ++ "\" \"%1\"";
    const document_icon = if (has_icon) install_config.install_placeholder ++ "\\app\\app-icon.ico" else install_config.launcher_placeholder;

    for (metadata.file_associations) |association| {
        const prog_id = try package.windowsProgId(allocator, metadata, association);
        const prog_key = try std.fmt.allocPrint(allocator, "Software\\Classes\\{s}", .{prog_id});
        for (association.extensions) |extension| {
            const extension_key = try std.fmt.allocPrint(allocator, "Software\\Classes\\.{s}", .{package.trimExtensionDot(extension)});
            try registry.append(allocator, .{ .key = extension_key, .value = prog_id });
            try cleanup.append(allocator, .{ .key = extension_key, .name = "", .if_value = prog_id });
        }
        try registry.append(allocator, .{ .key = prog_key, .value = association.name });
        try registry.append(allocator, .{ .key = prog_key, .name = "FriendlyTypeName", .value = association.name });
        try registry.append(allocator, .{ .key = try std.fmt.allocPrint(allocator, "{s}\\DefaultIcon", .{prog_key}), .value = document_icon });
        try registry.append(allocator, .{ .key = try std.fmt.allocPrint(allocator, "{s}\\shell\\open\\command", .{prog_key}), .value = open_command });
        try cleanup.append(allocator, .{ .key = prog_key });
    }
    for (metadata.url_schemes) |url_scheme| {
        const scheme_key = try std.fmt.allocPrint(allocator, "Software\\Classes\\{s}", .{url_scheme.scheme});
        try registry.append(allocator, .{ .key = scheme_key, .value = try std.fmt.allocPrint(allocator, "URL:{s}", .{url_scheme.scheme}) });
        try registry.append(allocator, .{ .key = scheme_key, .name = "URL Protocol", .value = "" });
        try registry.append(allocator, .{ .key = try std.fmt.allocPrint(allocator, "{s}\\shell\\open\\command", .{scheme_key}), .value = open_command });
        try cleanup.append(allocator, .{ .key = scheme_key });
    }
    // The app registers its notification identity (display name, icon and
    // toast activator) under this key itself, on its first notification;
    // the uninstaller removes it with the rest of the app.
    try cleanup.append(allocator, .{ .key = try std.fmt.allocPrint(allocator, "Software\\Classes\\AppUserModelId\\{s}", .{metadata.id}) });

    // The same list the app's updater verifies feeds with.
    var update_keys: std.ArrayList(u8) = .empty;
    if (metadata.updates.public_key) |primary| {
        try update_keys.appendSlice(allocator, primary);
        for (metadata.updates.public_keys) |key| {
            try update_keys.append(allocator, ',');
            try update_keys.appendSlice(allocator, key);
        }
    }

    return .{
        .bundle_id = metadata.id,
        .name = metadata.name,
        .display_name = metadata.displayName(),
        .version = metadata.version,
        // The uninstall entry's Publisher and the installer's CompanyName;
        // empty means no Publisher value and an empty CompanyName
        // (windows_nsis.zig).
        .publisher = metadata.publisher orelse "",
        .executable = executable,
        .icon = if (has_icon) "app-icon.ico" else "",
        .registry = try registry.toOwnedSlice(allocator),
        .registry_cleanup = try cleanup.toOwnedSlice(allocator),
        .update_public_keys = try update_keys.toOwnedSlice(allocator),
    };
}

test "an app's associations and URL schemes register through the installed launcher" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const associations = [_]manifest_tool.FileAssociationMetadata{.{ .name = "Markdown", .extensions = &.{"md"} }};
    const schemes = [_]manifest_tool.UrlSchemeMetadata{.{ .scheme = "acme-notes" }};
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.notes",
        .name = "notes",
        .display_name = "Acme Notes",
        .version = "1.2.3",
        .file_associations = &associations,
        .url_schemes = &schemes,
    };
    const config = try installConfig(arena, metadata, "notes.exe", true);
    try install_config.validate(config);
    try std.testing.expectEqualStrings("Acme Notes", config.display_name);
    // No publisher in the manifest, none in the configuration.
    try std.testing.expectEqualStrings("", config.publisher);
    try std.testing.expectEqualStrings("app-icon.ico", config.icon);
    try std.testing.expectEqualStrings("Software\\Classes\\.md", config.registry[0].key);
    try std.testing.expectEqualStrings("dev.example.notes.Markdown", config.registry[0].value);
    try std.testing.expectEqualStrings("\"{launcher}\" \"%1\"", config.registry[4].value);
    try std.testing.expectEqualStrings("Software\\Classes\\acme-notes\\shell\\open\\command", config.registry[7].key);
    // The extension's default value goes only while it still names this
    // app; the app's own ProgID and scheme keys go whole.
    try std.testing.expectEqualStrings("dev.example.notes.Markdown", config.registry_cleanup[0].if_value.?);
    try std.testing.expect(config.registry_cleanup[1].name == null);
    const identity = config.registry_cleanup[config.registry_cleanup.len - 1];
    try std.testing.expectEqualStrings("Software\\Classes\\AppUserModelId\\dev.example.notes", identity.key);
    try std.testing.expect(identity.name == null);
    // No updates block, no keys.
    try std.testing.expectEqualStrings("", config.update_public_keys);
    try std.testing.expectEqual(Scope.user, config.scope);
}

test "the manifest's publisher reaches the install configuration and the installer script" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const publisher = "示例软件 \"Beta\" & Co.";
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.notes",
        .name = "notes",
        .display_name = "Acme Notes",
        .version = "1.2.3",
        .publisher = publisher,
    };
    const config = try installConfig(arena, metadata, "notes.exe", false);
    try install_config.validate(config);
    try std.testing.expectEqualStrings(publisher, config.publisher);
    // The longest publisher the manifest accepts fits the configuration's
    // text limit.
    var longest = metadata;
    longest.publisher = "x" ** @import("app_manifest").max_publisher_bytes;
    try install_config.validate(try installConfig(arena, longest, "notes.exe", false));

    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-windows-installer-publisher";
    try cwd.deleteTree(io, root);
    defer cwd.deleteTree(io, root) catch {};
    try cwd.createDirPath(io, root ++ "/artifact/bin");
    try cwd.writeFile(io, .{ .sub_path = root ++ "/artifact/bin/notes.exe", .data = "app" });
    const options: Options = .{ .artifact_dir = root ++ "/artifact", .metadata = metadata, .executable = "notes.exe", .arch = .x86_64, .output_path = root ++ "/notes-setup.exe", .project_dir = root };
    try prepareImage(allocator, io, options);
    // The image's configuration records it too.
    const config_bytes = try cwd.readFileAlloc(io, root ++ "/artifact/" ++ install_config.file_name, allocator, .limited(install_config.max_config_bytes));
    defer allocator.free(config_bytes);
    var parsed = try install_config.parse(allocator, config_bytes);
    defer parsed.deinit();
    try std.testing.expectEqualStrings(publisher, parsed.value.publisher);

    const script = try nsisScript(arena, io, options);
    try std.testing.expectEqualStrings(publisher, script.publisher);
    var text: std.Io.Writer.Allocating = .init(arena);
    try windows_nsis.write(&text.writer, script);
    const key = "\"Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\dev.example.notes\"";
    try std.testing.expect(std.mem.indexOf(u8, text.written(), "WriteRegStr SHCTX " ++ key ++ " \"Publisher\" \"示例软件 $\\\"Beta$\\\" & Co.\"\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text.written(), "\"CompanyName\" \"示例软件 $\\\"Beta$\\\" & Co.\"\n") != null);
}

test "the image carries the launcher and the update keys, and the update archive is the image" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-windows-image";
    try cwd.deleteTree(io, root);
    defer cwd.deleteTree(io, root) catch {};
    try cwd.createDirPath(io, root ++ "/artifact/bin");
    try cwd.createDirPath(io, root ++ "/artifact/install");
    try cwd.writeFile(io, .{ .sub_path = root ++ "/artifact/bin/notes.exe", .data = "app" });
    try cwd.writeFile(io, .{ .sub_path = root ++ "/artifact/install/register-file-types.ps1", .data = "script" });

    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.notes",
        .name = "notes",
        .version = "1.2.3",
        .updates = .{
            .feed_url = "https://example.com/{target}/native-update.json",
            .public_key = "wFDFY3pE+oYp//PMzOIwDLNipj2Z2V/FQUUmb0MyRFo=",
            .public_keys = &.{"11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo="},
        },
    };
    const options: Options = .{ .artifact_dir = root ++ "/artifact", .metadata = metadata, .executable = "notes.exe", .arch = .x86_64, .output_path = root ++ "/notes-update.zip" };
    try prepareImage(allocator, io, options);
    try createUpdateArchive(allocator, io, options);

    // The image's configuration records no scope (the registry does) and
    // every update key.
    const config_bytes = try cwd.readFileAlloc(io, root ++ "/artifact/" ++ install_config.file_name, allocator, .limited(install_config.max_config_bytes));
    defer allocator.free(config_bytes);
    var config = try install_config.parse(allocator, config_bytes);
    defer config.deinit();
    try std.testing.expectEqual(Scope.user, config.value.scope);
    try std.testing.expectEqualStrings("wFDFY3pE+oYp//PMzOIwDLNipj2Z2V/FQUUmb0MyRFo=,11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=", config.value.update_public_keys);

    try cwd.createDirPath(io, root ++ "/extracted");
    var extracted = try cwd.openDir(io, root ++ "/extracted", .{});
    defer extracted.close(io);
    var archive = try cwd.openFile(io, root ++ "/notes-update.zip", .{});
    defer archive.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = archive.reader(io, &buffer);
    try std.zip.extract(extracted, &reader, .{});
    const launcher = try extracted.readFileAlloc(io, launcher_file_in_image, allocator, .unlimited);
    defer allocator.free(launcher);
    try std.testing.expectEqualSlices(u8, launcher_x86_64, launcher);
    try std.testing.expectError(error.FileNotFound, extracted.access(io, "install/register-file-types.ps1", .{}));
    try extracted.access(io, "bin/notes.exe", .{});
    try extracted.access(io, install_config.file_name, .{});
}

test "the installer follows the manifest's installer object, and --install-scope replaces its mode" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-windows-installer-script";
    try cwd.deleteTree(io, root);
    defer cwd.deleteTree(io, root) catch {};
    try cwd.createDirPath(io, root ++ "/project/artifact/bin");
    try cwd.writeFile(io, .{ .sub_path = root ++ "/project/artifact/bin/notes.exe", .data = "app" });
    try cwd.writeFile(io, .{ .sub_path = root ++ "/project/artifact/app-icon.ico", .data = "icon" });

    const languages = [_][]const u8{"zh-CN"};
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.notes",
        .name = "notes",
        .display_name = "Acme: Notes",
        .version = "1.2.3",
        .installer = .{
            .install_mode = "both",
            .license = "LICENSE.txt",
            .languages = &languages,
            .webview2_min_version = "110.0.1587.40",
        },
        .windows_sign_command = "signtool sign /a %1",
    };
    var options: Options = .{
        .artifact_dir = root ++ "/project/artifact",
        .metadata = metadata,
        .executable = "notes.exe",
        .arch = .aarch64,
        .output_path = root ++ "/project/notes-setup.exe",
        .project_dir = root ++ "/project",
        .webview2_layer = true,
    };
    options.no_sign = true;
    try prepareImage(allocator, io, options);
    var unsigned_script: std.Io.Writer.Allocating = .init(arena);
    try windows_nsis.write(&unsigned_script.writer, try nsisScript(arena, io, options));
    try std.testing.expect(std.mem.indexOf(u8, unsigned_script.written(), "!finalize") == null);
    try std.testing.expect(std.mem.indexOf(u8, unsigned_script.written(), "!uninstfinalize") == null);
    options.no_sign = false;
    const script = try nsisScript(arena, io, options);
    try std.testing.expectEqual(windows_nsis.InstallMode.both, script.install_mode);
    try std.testing.expectEqualStrings("Acme Notes", script.folder_name);
    try std.testing.expectEqual(windows_nsis.Arch.aarch64, script.arch);
    try std.testing.expectEqualStrings("app-icon.ico", script.icon.?);
    try std.testing.expect(std.fs.path.isAbsolute(script.image_dir));
    try std.testing.expect(std.fs.path.isAbsolute(script.output_path));
    try std.testing.expect(std.mem.endsWith(u8, script.license.?, "LICENSE.txt"));
    try std.testing.expect(std.fs.path.isAbsolute(script.license.?));
    try std.testing.expectEqual(@as(usize, 1), script.languages.len);
    try std.testing.expectEqualStrings("SimpChinese", script.languages[0].nsis_name);
    try std.testing.expectEqualStrings("110.0.1587.40", script.webview2.?.min_version.?);
    try std.testing.expectEqual(@as(usize, 4), script.sign_command.?.len);
    // The image the updater replaces: launcher, configuration, binaries.
    var names: usize = 0;
    for (script.image) |entry| {
        if (std.mem.eql(u8, entry.path, launcher_file_in_image) or std.mem.eql(u8, entry.path, install_config.file_name) or std.mem.eql(u8, entry.path, "bin/notes.exe")) names += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), names);

    options.scope = .machine;
    options.webview2_layer = false;
    const machine = try nsisScript(arena, io, options);
    try std.testing.expectEqual(windows_nsis.InstallMode.per_machine, machine.install_mode);
    try std.testing.expect(machine.webview2 == null);
    options.scope = .user;
    try std.testing.expectEqual(windows_nsis.InstallMode.current_user, (try nsisScript(arena, io, options)).install_mode);
    options.metadata.installer.webview2 = "skip";
    options.webview2_layer = true;
    try std.testing.expect((try nsisScript(arena, io, options)).webview2 == null);
}

test "image preparation signs only the launcher it writes, and a signing failure stops it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-windows-image-sign";
    try cwd.deleteTree(io, root);
    defer cwd.deleteTree(io, root) catch {};
    try cwd.createDirPath(io, root ++ "/artifact/bin");
    try cwd.writeFile(io, .{ .sub_path = root ++ "/artifact/bin/notes.exe", .data = "app" });
    try cwd.writeFile(io, .{ .sub_path = root ++ "/artifact/bin/helper.exe", .data = "helper" });

    const windows = @import("builtin").os.tag == .windows;
    try cwd.writeFile(io, .{
        .sub_path = if (windows) root ++ "/sign.cmd" else root ++ "/sign.sh",
        .data = if (windows)
            "@if not exist \"%~1\" exit /b 1\r\n@if exist reject exit /b 1\r\n@echo %~nx1>>signed.txt\r\n"
        else
            \\test -f "$1" || exit 1
            \\if test -f reject; then exit 1; fi
            \\basename "$1" >> signed.txt
        ,
    });
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.notes",
        .name = "notes",
        .version = "1.2.3",
        .external_bin = &.{.{ .path = "vendor/helper.exe" }},
        .windows_sign_command = if (windows) "cmd.exe /d /c .\\sign.cmd %1" else "sh sign.sh %1",
    };
    var options: Options = .{ .artifact_dir = root ++ "/artifact", .project_dir = root, .metadata = metadata, .executable = "notes.exe", .arch = .x86_64, .output_path = root ++ "/unused", .no_sign = true };
    try prepareImage(allocator, io, options);
    try std.testing.expectError(error.FileNotFound, cwd.access(io, root ++ "/signed.txt", .{}));
    options.no_sign = false;
    try prepareImage(allocator, io, options);
    const log = try cwd.readFileAlloc(io, root ++ "/signed.txt", allocator, .unlimited);
    defer allocator.free(log);
    try std.testing.expectEqualStrings(launcher_file_in_image, std.mem.trim(u8, log, " \r\n"));

    try cwd.writeFile(io, .{ .sub_path = root ++ "/reject", .data = "" });
    try std.testing.expectError(error.SignCommandFailed, prepareImage(allocator, io, options));
}
