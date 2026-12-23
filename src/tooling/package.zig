const std = @import("std");
const android_tool = @import("android.zig");
const app_icon_tool = @import("app_icon");
const assets_tool = @import("assets.zig");
const buildgraph = @import("buildgraph.zig");
const cef = @import("cef.zig");
const xml_plist = @import("xml_plist.zig");
const MacosPrivacy = @import("macos_privacy.zig").MacosPrivacy;
const codesign = @import("codesign.zig");
const dmg_layout = @import("dmg_layout.zig");
const diagnostics = @import("diagnostics");
const ios_tool = @import("ios.zig");
const linux_appimage = @import("linux_appimage.zig");
const manifest_tool = @import("manifest.zig");
const web_engine_tool = @import("web_engine.zig");
const windows_installer = @import("windows_installer.zig");
const windows_signing = @import("windows_signing.zig");
const windows_nsis = @import("windows_nsis.zig");
const xcodeproj_tool = @import("xcodeproj.zig");
const zip_writer = @import("zip_writer.zig");

/// The SDK's default app icon (kept in sync by `zig build generate-icon`):
/// what a bundle ships when app.zon configures no usable icon at all, so
/// a fresh package is never a text placeholder pretending to be an icon.
const default_icon_icns = @embedFile("default_icon.icns");
/// The same default as a PNG source, for targets whose icons re-render
/// from a square source (the iOS asset catalog).
const default_icon_png = @embedFile("default_icon.png");

pub const PackageTarget = enum {
    macos,
    windows,
    linux,
    ios,
    android,

    pub fn parse(value: []const u8) ?PackageTarget {
        inline for (@typeInfo(PackageTarget).@"enum".fields) |field| {
            if (std.mem.eql(u8, value, field.name)) return @enumFromInt(field.value);
        }
        return null;
    }
};

pub const SigningMode = enum {
    none,
    adhoc,
    identity,

    pub fn parse(value: []const u8) ?SigningMode {
        if (std.mem.eql(u8, value, "none")) return .none;
        if (std.mem.eql(u8, value, "adhoc") or std.mem.eql(u8, value, "ad-hoc")) return .adhoc;
        if (std.mem.eql(u8, value, "identity")) return .identity;
        return null;
    }
};

pub const WebEngine = web_engine_tool.Engine;

pub const SigningConfig = struct {
    mode: SigningMode = .none,
    identity: ?[]const u8 = null,
    entitlements: ?[]const u8 = null,
    profile: ?[]const u8 = null,
};

pub const PackageOptions = struct {
    metadata: manifest_tool.Metadata,
    target: PackageTarget = .macos,
    optimize: []const u8 = "Debug",
    output_path: []const u8,
    /// Project root used to resolve app.zon-relative packaging inputs such
    /// as a custom DMG background. The CLI derives it from --manifest.
    project_dir: []const u8 = ".",
    binary_path: ?[]const u8 = null,
    /// Phase-1 TypeScript service host. Desktop packages place this next
    /// to the app executable so the generated runner can resolve it by
    /// sibling name and both executables enter the signing boundary.
    service_binary_path: ?[]const u8 = null,
    assets_dir: []const u8 = "assets",
    frontend: ?manifest_tool.FrontendMetadata = null,
    web_engine: WebEngine = .system,
    /// The `--web-layer` flag, when the caller passed one: beats app.zon's
    /// `.webview_layer` the same way `-Dweb-layer` beats it in the build
    /// graph. The standard build graphs always pass their RESOLVED layer
    /// decision here (include|exclude), so a graph-driven package never
    /// re-infers what the graph already compiled into the exe. Null means
    /// the manifest field decides.
    web_layer_setting: ?manifest_tool.WebViewLayerSetting = null,
    cef_dir: []const u8 = web_engine_tool.default_cef_dir,
    signing: SigningConfig = .{},
    no_sign: bool = false,
    archive: bool = false,
    /// Submit the final macOS distribution artifact to Apple's notary service,
    /// then staple and validate its ticket. Requires identity signing and a
    /// notarytool Keychain profile in `signing.profile`.
    notarize: bool = false,
    /// Emit the archive consumed by the native updater. On macOS it is a
    /// ZIP containing exactly the packaged .app (unlike the user-facing
    /// DMG); on Windows a ZIP of the install image the installer installs
    /// (windows_installer.zig); on Linux the AppImage itself, so it needs
    /// `appimage`.
    update_archive: bool = false,
    /// Emit the NSIS installer beside a Windows artifact
    /// (windows_installer.zig, windows_nsis.zig). Windows only; needs
    /// makensis 3.08 or later on the packaging host.
    installer: bool = false,
    /// `--install-scope`: who the installer installs for, replacing the
    /// manifest's `installer.install_mode`. Only with `installer`; null
    /// when the flag was not given.
    install_scope: ?InstallScope = null,
    /// `--makensis`: the makensis to build the installer with, instead of
    /// looking for one (windows_nsis.find). Only with `installer`.
    makensis_path: ?[]const u8 = null,
    /// Emit an AppImage beside a Linux artifact (linux_appimage.zig).
    /// Linux targets, built on a Linux host with mksquashfs.
    appimage: bool = false,
    /// `--appimage-runtime`: a local copy of the pinned AppImage runtime
    /// to use instead of the cached download. Only with `appimage`.
    appimage_runtime: ?[]const u8 = null,
    /// The runtime `appimage_runtime` is held to instead of the pinned
    /// release for the executable's architecture. Tests only: they hand in
    /// a stand-in runtime, since the real one would be downloaded.
    appimage_runtime_pin: ?linux_appimage.Runtime = null,
    /// The process environment, when the caller has one (the CLI). The
    /// Android artifact probes it for the SDK/NDK toolchain to assemble
    /// the debug APK; without it the generated project is still complete
    /// and the assembly is skipped with a notice — which also keeps
    /// package unit tests hermetic.
    env_map: ?*std.process.Environ.Map = null,
};

/// Whether the app source tree declares the TypeScript service class. This
/// guards CLI auto-discovery so a stale installed helper is never added to a
/// package after the app's services have been removed.
pub fn projectHasTypeScriptServices(allocator: std.mem.Allocator, io: std.Io, project_dir: []const u8) !bool {
    const services_path = try std.fs.path.join(allocator, &.{ project_dir, "src", "services" });
    defer allocator.free(services_path);
    var dir = std.Io.Dir.cwd().openDir(io, services_path, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.basename, ".ts") and
            !std.mem.endsWith(u8, entry.basename, ".d.ts")) return true;
    }
    return false;
}

/// Locate the service host installed by a normal `native build`. Explicit
/// package inputs still win; this is the CLI's no-flag fallback twin of the
/// main executable discovery.
pub fn discoverInstalledServiceBinary(
    allocator: std.mem.Allocator,
    io: std.Io,
    project_dir: []const u8,
    app_name: []const u8,
    target: PackageTarget,
) !?[]const u8 {
    const suffix: []const u8 = if (target == .windows) ".exe" else "";
    const file_name = try std.fmt.allocPrint(allocator, "{s}_services{s}", .{ app_name, suffix });
    defer allocator.free(file_name);
    const candidate = try std.fs.path.join(allocator, &.{ project_dir, "zig-out", "bin", file_name });
    var file = std.Io.Dir.cwd().openFile(io, candidate, .{}) catch {
        allocator.free(candidate);
        return null;
    };
    file.close(io);
    return candidate;
}

/// The Windows subsystem verdict the packaging posture check reaches:
/// `gui` and `console` only when the PE optional header actually said
/// so, `unknown` when the probe proved nothing — non-PE or truncated
/// bytes, a headerless image, an `e_lfanew` past the header ceiling, a
/// benign read error, or some other declared subsystem entirely
/// (native, EFI, ...). No surface may claim a subsystem the parse
/// never established.
pub const WindowsSubsystem = enum { gui, console, unknown };

pub const PackageStats = struct {
    path: []const u8,
    artifact_name: []const u8 = "",
    target: PackageTarget = .macos,
    signing_mode: SigningMode = .none,
    /// True when a signing mode that claims to sign (adhoc or identity)
    /// ran AND the result passed `codesign --verify --deep --strict`:
    /// the proof behind the report's "signed, verified" line. A package
    /// whose signing or verification fails never produces stats at all.
    signing_verified: bool = false,
    signing_skipped: bool = false,
    notarized: bool = false,
    asset_count: usize = 0,
    web_engine: WebEngine = .system,
    web_layer: ?manifest_tool.WebLayer = null,
    archive_path: ?[]const u8 = null,
    update_archive_path: ?[]const u8 = null,
    installer_path: ?[]const u8 = null,
    appimage_path: ?[]const u8 = null,
    /// The Windows subsystem verdict: `console` when the package
    /// wrapped a CONSOLE-subsystem exe (the app will flash a terminal
    /// window behind itself on every launch), `gui` for a GUI-subsystem
    /// exe, `unknown` when the probe could not establish either, and
    /// null when the check never ran (non-Windows target, or no binary
    /// to probe). Release-shaped `native build` exes are GUI-subsystem,
    /// so console only fires for stale or hand-supplied binaries — the
    /// packager warns and the report carries the truth (pinned by tests
    /// over a synthetic PE header).
    windows_subsystem: ?WindowsSubsystem = null,
};

/// The web-layer verdict for a package, from the same declare-to-use
/// inference the build graph runs — fed the RESOLVED engine
/// (`--web-engine` orelse app.zon, resolved by the CLI before packaging)
/// so a Chromium flag on a system manifest still ships the layer, and
/// the RESOLVED layer setting (`--web-layer` orelse app.zon) so a
/// flag-overridden exe is packaged under the decision it was built with.
/// Metadata that cannot be inferred (invalid or contradictory
/// `.webview_layer`) keeps the layer here — `createPackage` refuses
/// those loudly up front, and the direct artifact helpers must not
/// silently strip a layer on bad input.
fn webLayerFor(options: PackageOptions) manifest_tool.WebLayer {
    return manifest_tool.webLayerResolved(options.metadata, options.web_engine, options.web_layer_setting) catch .{ .enabled = true, .reason = .declared_include };
}

/// The verdict line's engine half: what web layer this artifact ships.
fn webLayerEngineName(layer: manifest_tool.WebLayer, target: PackageTarget, web_engine: WebEngine) []const u8 {
    if (!layer.enabled) return "none";
    if (web_engine == .chromium) return "chromium";
    return if (target == .windows) "webview2" else "system";
}

pub fn artifactName(buffer: []u8, metadata: manifest_tool.Metadata, target: PackageTarget, optimize: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{s}-{s}-{s}-{s}{s}", .{
        metadata.name,
        metadata.version,
        @tagName(target),
        optimize,
        artifactSuffix(target),
    });
}

/// Who the Windows installer installs for: `user` (the current user,
/// under %LOCALAPPDATA%\Programs) or `machine` (all users, under Program
/// Files, with administrator approval).
pub const InstallScope = windows_installer.Scope;

pub fn createPackage(allocator: std.mem.Allocator, io: std.Io, options: PackageOptions) !PackageStats {
    if (options.install_scope != null and (!options.installer or options.target != .windows)) {
        std.debug.print("error: --install-scope applies to the Windows installer; pass it with --target windows --installer\n", .{});
        return error.InstallScopeRequiresInstaller;
    }
    if (options.makensis_path != null and (!options.installer or options.target != .windows)) {
        std.debug.print("error: --makensis applies to the Windows installer; pass it with --target windows --installer\n", .{});
        return error.MakensisRequiresInstaller;
    }
    try validateAppImageOptions(options);
    // Keep the manifest's accessory-app safety invariant at the artifact
    // boundary too. CLI package verbs and direct callers receive Metadata,
    // not the typed manifest that `native validate` checks, so without this
    // guard they could emit LSUIElement=true for an app with no status-item
    // route back to its hidden windows.
    if (!options.metadata.dock_visible and !metadataHasCapability(options.metadata, "tray")) {
        std.debug.print("error: app.zon dock_visible = false requires the \"tray\" capability: an accessory app has no Dock/app-switcher route back to hidden windows - add \"tray\" to .capabilities and install a status item, or keep dock_visible = true (the default)\n", .{});
        return error.MissingTrayCapability;
    }
    // The package boundary of the reject-conflicts contract: an exclude
    // (from `--web-layer` or app.zon) against declared web content — or
    // against a resolved Chromium engine — never becomes an artifact.
    _ = manifest_tool.webLayerResolved(options.metadata, options.web_engine, options.web_layer_setting) catch |err| {
        switch (err) {
            error.WebViewLayerConflict => std.debug.print("error: {s}\n", .{if (options.web_layer_setting == .exclude) manifest_tool.web_layer_flag_conflict_message else manifest_tool.web_layer_conflict_message}),
            error.InvalidWebViewLayer => std.debug.print("error: app.zon webview_layer is invalid - expected \"auto\", \"include\", or \"exclude\"\n", .{}),
        }
        return err;
    };
    try validateWebEngineTarget(options.target, options.web_engine);
    if (options.no_sign and options.target == .macos) {
        const conflict: ?[]const u8 = if (options.signing.mode == .adhoc)
            "--signing adhoc"
        else if (options.signing.mode == .identity)
            "--signing identity"
        else if (options.signing.identity != null)
            "--identity"
        else if (options.notarize)
            "--notarize"
        else
            null;
        if (conflict) |flag| {
            std.debug.print("error: --no-sign conflicts with {s}\n", .{flag});
            return error.ConflictingSigningOptions;
        }
    }
    if (options.notarize) {
        if (options.target != .macos) {
            std.debug.print("error: notarization is supported only for macOS packages\n", .{});
            return error.UnsupportedNotarizationTarget;
        }
        if (options.signing.mode != .identity) {
            std.debug.print("error: --notarize requires --signing identity and a Developer ID Application certificate\n", .{});
            return error.NotarizationRequiresIdentity;
        }
        if (options.signing.profile == null) {
            std.debug.print("error: --notarize requires --notary-profile <name>; create it with `xcrun notarytool store-credentials <name>`\n", .{});
            return error.MissingNotaryProfile;
        }
    }
    if (options.target == .macos and options.archive) {
        manifest_tool.validateDmgPackageSettings(options.metadata) catch |err| {
            std.debug.print("error: app.zon dmg settings are invalid ({s})\n", .{@errorName(err)});
            return err;
        };
        if (try manifest_tool.checkDmgSources(allocator, io, options.project_dir, options.metadata.dmg)) |message| {
            std.debug.print("error: {s}\n", .{message});
            return error.InvalidDmgSource;
        }
    }
    // The sign command, the installer's settings, and makensis, before any
    // artifact exists.
    if (options.target == .windows) {
        manifest_tool.validateSigningSettings(allocator, options.metadata) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                std.debug.print("error: {s}\n", .{manifest_tool.signingSettingsMessage(err)});
                return err;
            },
        };
        // The executables, the install configuration and the installer all
        // carry the publisher; refuse a malformed one here, by name.
        if (options.metadata.publisher) |publisher| manifest_tool.validatePublisher(publisher) catch |err| {
            std.debug.print("error: {s}\n", .{manifest_tool.publisher_message});
            return err;
        };
    }
    if (options.target == .windows and (options.installer or options.update_archive)) {
        try checkInstallerSettings(allocator, io, options);
    }
    if (missingPublisherWarning(options)) |warning| std.debug.print("{s}", .{warning});
    const makensis: ?[]const u8 = if (options.target == .windows and options.installer)
        try windows_nsis.find(allocator, io, .{ .explicit = options.makensis_path, .env_map = options.env_map })
    else
        null;
    defer if (makensis) |path| allocator.free(path);
    var stats = switch (options.target) {
        .macos => try createMacosApp(allocator, io, options),
        .windows, .linux => try createDesktopArtifact(allocator, io, options),
        .ios => try createIosArtifact(allocator, io, options),
        .android => try createAndroidArtifact(allocator, io, options),
    };
    if (options.notarize) {
        try runNotarization(allocator, io, options.output_path, options.signing.profile.?, true);
    }
    const archive_arch = if (options.archive or (options.target == .macos and options.update_archive))
        try archiveArchitecture(allocator, io, options)
    else
        null;
    if (options.archive) {
        const archive_path = try createArchive(allocator, io, options, archive_arch);
        if (archive_path) |path| {
            stats.archive_path = path;
            if (options.target == .macos and options.signing.mode == .identity) {
                try signDistributionArtifact(allocator, io, path, options.signing.identity.?);
            }
            if (options.notarize) {
                try runNotarization(allocator, io, path, options.signing.profile.?, false);
            }
        }
    }
    if (options.notarize) {
        stats.notarized = true;
    }
    if (options.appimage) {
        stats.appimage_path = try createAppImageFile(allocator, io, options);
    }
    // One install image for the update archive and the installer, signed
    // once.
    const windows_image: ?WindowsImage = if (options.target == .windows and (options.update_archive or options.installer))
        try prepareWindowsImage(allocator, io, options, makensis)
    else
        null;
    defer if (windows_image) |image| image.deinit(allocator);
    if (options.update_archive) {
        if (!options.metadata.updates.enabled()) return error.UpdatesNotConfigured;
        stats.update_archive_path = switch (options.target) {
            .macos => try createUpdateArchive(allocator, io, options, archive_arch),
            .windows => try windows_image.?.build(allocator, io, .update_archive),
            // The AppImage is the release (validateAppImageOptions).
            .linux => try allocator.dupe(u8, stats.appimage_path.?),
            else => return error.UnsupportedUpdateTarget,
        };
    }
    if (options.installer) {
        if (options.target != .windows) return error.UnsupportedInstallerTarget;
        stats.installer_path = try windows_image.?.build(allocator, io, .setup);
    }
    stats.signing_skipped = options.no_sign and options.target != .android;
    return stats;
}

/// The warning a Windows installer build prints when the manifest names no
/// publisher: the Settings > Apps entry the installer writes would show
/// none. Only the installer writes that entry, so a plain artifact or an
/// update archive alone does not warn.
fn missingPublisherWarning(options: PackageOptions) ?[]const u8 {
    if (options.target != .windows or !options.installer or options.metadata.publisher != null) return null;
    return manifest_tool.missing_publisher_warning;
}

/// The manifest's `installer` object: its values, and for an installer
/// the license and hooks files it names.
fn checkInstallerSettings(allocator: std.mem.Allocator, io: std.Io, options: PackageOptions) !void {
    manifest_tool.validateInstallerSettings(options.metadata.installer) catch {
        std.debug.print("error: {s}\n", .{manifest_tool.installer_settings_message});
        return error.InvalidInstallerSettings;
    };
    if (!options.installer) return;
    if (try manifest_tool.checkInstallerSources(allocator, io, options.project_dir, options.metadata.installer)) |message| {
        defer allocator.free(message);
        std.debug.print("error: {s}\n", .{message});
        return error.InvalidInstallerSource;
    }
}

/// The Windows artifact directory as an install image (prepareImage), for
/// the architecture of the packaged executable.
const WindowsImage = struct {
    options: windows_installer.Options,

    fn deinit(self: WindowsImage, allocator: std.mem.Allocator) void {
        allocator.free(self.options.executable);
    }

    /// The installer or the update archive, beside the artifact directory.
    fn build(self: WindowsImage, allocator: std.mem.Allocator, io: std.Io, kind: enum { setup, update_archive }) ![]const u8 {
        const file_name = switch (kind) {
            .setup => try windows_installer.setupFileName(allocator, self.options.metadata, self.options.arch),
            .update_archive => try windows_installer.updateArchiveFileName(allocator, self.options.metadata, self.options.arch),
        };
        defer allocator.free(file_name);
        const path = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(self.options.artifact_dir) orelse ".", file_name });
        errdefer allocator.free(path);
        var options = self.options;
        options.output_path = path;
        switch (kind) {
            .setup => try windows_installer.createSetup(allocator, io, options),
            .update_archive => try windows_installer.createUpdateArchive(allocator, io, options),
        }
        return path;
    }
};

fn prepareWindowsImage(allocator: std.mem.Allocator, io: std.Io, options: PackageOptions, makensis: ?[]const u8) !WindowsImage {
    const binary_path = options.binary_path orelse {
        std.debug.print("error: --installer and --update-archive need the app executable; pass --binary\n", .{});
        return error.MissingBinary;
    };
    const arch: windows_installer.Arch = if (try peExecutableIsArm64(io, binary_path)) .aarch64 else .x86_64;
    const executable = try std.fmt.allocPrint(allocator, "{s}.exe", .{options.metadata.name});
    errdefer allocator.free(executable);
    const image: WindowsImage = .{ .options = .{
        .artifact_dir = options.output_path,
        .metadata = options.metadata,
        .executable = executable,
        .arch = arch,
        .output_path = "",
        .no_sign = options.no_sign,
        .scope = options.install_scope,
        .project_dir = options.project_dir,
        .makensis = makensis orelse "makensis",
        .webview2_layer = options.web_engine == .system and webLayerFor(options).enabled,
    } };
    try windows_installer.prepareImage(allocator, io, image.options);
    return image;
}

/// The AppImage flags' rules, checked before any artifact is written.
fn validateAppImageOptions(options: PackageOptions) !void {
    if (options.appimage and options.target != .linux) {
        std.debug.print("error: --appimage builds a Linux AppImage; pass it with --target linux\n", .{});
        return error.AppImageRequiresLinuxTarget;
    }
    if (options.appimage_runtime != null and !options.appimage) {
        std.debug.print("error: --appimage-runtime names the runtime of an AppImage; pass it with --appimage\n", .{});
        return error.AppImageRuntimeRequiresAppImage;
    }
    if (options.target == .linux and options.update_archive and !options.appimage) {
        std.debug.print("error: a Linux release is an AppImage; pass --appimage with --update-archive\n", .{});
        return error.UpdateArchiveRequiresAppImage;
    }
    if (options.appimage and @import("builtin").os.tag != .linux) {
        std.debug.print("error: an AppImage builds on a Linux host, with mksquashfs from squashfs-tools; package --target linux --appimage there\n", .{});
        return error.UnsupportedAppImageHost;
    }
}

/// The AppImage beside the Linux artifact directory, for the
/// architecture of the packaged executable.
fn createAppImageFile(allocator: std.mem.Allocator, io: std.Io, options: PackageOptions) ![]const u8 {
    const binary_path = options.binary_path orelse {
        std.debug.print("error: --appimage needs the app executable; pass --binary\n", .{});
        return error.MissingBinary;
    };
    const arch = linux_appimage.executableArchAtPath(io, binary_path) catch |err| {
        std.debug.print("error: {s} is not a 64-bit x86_64 or aarch64 Linux executable, so no AppImage runtime fits it\n", .{binary_path});
        return err;
    };
    const file_name = try linux_appimage.fileName(allocator, options.metadata.name, options.metadata.version, arch);
    defer allocator.free(file_name);
    const path = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(options.output_path) orelse ".", file_name });
    errdefer allocator.free(path);
    const runtime = try linux_appimage.resolveRuntime(allocator, io, options.env_map, options.appimage_runtime_pin orelse arch.runtime(), options.appimage_runtime);
    defer allocator.free(runtime);
    const icon = try appImageIconAlloc(allocator, io, options.output_path);
    defer allocator.free(icon);
    try linux_appimage.create(allocator, io, .{
        .artifact_dir = options.output_path,
        .bundle_id = options.metadata.id,
        .executable = options.metadata.name,
        .icon_png = icon,
        .runtime = runtime,
        .output_path = path,
    });
    return path;
}

/// The AppImage's icon: the artifact's 256-pixel hicolor icon, or the
/// SDK's default icon when the app configures none.
fn appImageIconAlloc(allocator: std.mem.Allocator, io: std.Io, artifact_dir: []const u8) ![]u8 {
    const icon_path = try std.fs.path.join(allocator, &.{ artifact_dir, "share", "icons", "hicolor", "256x256", "apps", "app-icon.png" });
    defer allocator.free(icon_path);
    if (readPath(allocator, io, icon_path)) |bytes| return bytes else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    var source = switch (try app_icon_tool.loadSource(allocator, default_icon_png, .png)) {
        .ok => |loaded| loaded,
        .issue => return error.InvalidIconSource,
    };
    defer source.deinit(allocator);
    return app_icon_tool.buildSquarePng(allocator, &source, 256) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidIconSource,
    };
}

fn metadataHasCapability(metadata: manifest_tool.Metadata, name: []const u8) bool {
    for (metadata.capabilities) |capability| {
        if (std.mem.eql(u8, capability, name)) return true;
    }
    return false;
}

fn validateWebEngineTarget(target: PackageTarget, web_engine: WebEngine) !void {
    if (web_engine != .chromium) return;
    switch (target) {
        .macos, .ios, .android => {},
        .windows, .linux => return error.UnsupportedWebEngine,
    }
}

pub fn printDiagnostic(stats: PackageStats) void {
    var buffer: [256]u8 = undefined;
    var message_buffer: [192]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    diagnostics.formatShort(.{
        .severity = .info,
        .code = diagnostics.code("package", "created"),
        .message = std.fmt.bufPrint(&message_buffer, "created {s} artifact at {s}", .{ @tagName(stats.target), stats.path }) catch "created package",
    }, &writer) catch return;
    std.debug.print("{s}\n", .{writer.buffered()});
    if (stats.web_layer) |layer| {
        std.debug.print("  web layer: {s} ({s})\n", .{ webLayerEngineName(layer, stats.target, stats.web_engine), layer.sourceText() });
    }
    if (stats.signing_skipped) {
        std.debug.print("  signing: skipped (--no-sign)\n", .{});
    } else if (stats.signing_verified) {
        std.debug.print("  signing: {s} (signed, verified)\n", .{@tagName(stats.signing_mode)});
    }
    if (stats.notarized) {
        std.debug.print("  notarization: accepted, stapled, validated\n", .{});
    }
    if (stats.windows_subsystem) |subsystem| {
        switch (subsystem) {
            .console => std.debug.print("  subsystem: console (a terminal window opens behind the app - rebuild with `native build`)\n", .{}),
            .gui => std.debug.print("  subsystem: gui\n", .{}),
            .unknown => std.debug.print("  subsystem: unknown (unrecognized executable format)\n", .{}),
        }
    }
    if (stats.archive_path) |archive| {
        std.debug.print("  archive: {s}\n", .{archive});
    }
    if (stats.update_archive_path) |archive| {
        std.debug.print("  update archive: {s}\n", .{archive});
    }
    if (stats.installer_path) |installer| {
        std.debug.print("  installer: {s}\n", .{installer});
    }
    if (stats.appimage_path) |appimage| {
        std.debug.print("  appimage: {s}\n", .{appimage});
    }
}

fn createUpdateArchive(allocator: std.mem.Allocator, io: std.Io, options: PackageOptions, arch: ?ArchiveArch) ![]const u8 {
    const archive_path = try archivePath(allocator, options, arch, .update);
    errdefer allocator.free(archive_path);
    const app_path = try absolutePathAlloc(allocator, io, options.output_path);
    defer allocator.free(app_path);
    const archive_command_path = try absolutePathAlloc(allocator, io, archive_path);
    defer allocator.free(archive_command_path);
    if (!runArchiveCommand(io, &.{ "/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app_path, archive_command_path }, null)) {
        std.debug.print("error: update archive creation failed for {s}\n", .{archive_path});
        return error.UpdateArchiveFailed;
    }
    return archive_path;
}

pub fn createLocalPackage(io: std.Io, output_path: []const u8) !PackageStats {
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.native_sdk.local",
        .name = "native-sdk-local",
        .version = "0.1.0",
    };
    return createMacosApp(std.heap.page_allocator, io, .{
        .metadata = metadata,
        .output_path = output_path,
        .binary_path = null,
    });
}

const update_helper_path = "Contents/Helpers/native-update";

/// Use the SDK source installed with the CLI, including direct native package
/// invocations that did not run the generated app's Zig build graph.
fn packageUpdateHelper(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, options: PackageOptions) !void {
    if (!options.metadata.updates.enabled()) {
        dir.deleteFile(io, update_helper_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        return;
    }
    const sdk_root = if (options.env_map) |env| try buildgraph.resolveFrameworkRoot(allocator, io, env) else null;
    defer if (sdk_root) |path| allocator.free(path);
    const source = try std.fs.path.join(allocator, &.{ sdk_root orelse ".", "src/platform/macos/update/build-helper.sh" });
    defer allocator.free(source);
    try dir.createDirPath(io, "Contents/Helpers");
    const output = try std.fs.path.join(allocator, &.{ options.output_path, update_helper_path });
    defer allocator.free(output);
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(allocator);
    const zig = if (options.env_map) |env| try @import("toolchain.zig").resolveZig(allocator, io, env, .{}) else try allocator.dupe(u8, "zig");
    defer allocator.free(zig);
    try args.appendSlice(allocator, &.{ "/bin/bash", source, zig, output });
    const slices = if (options.binary_path) |binary| try macosArchitectures(allocator, io, binary) else null;
    defer if (slices) |archs| allocator.free(archs);
    if (slices) |archs| {
        var names = std.mem.tokenizeAny(u8, archs, " \r\n\t");
        while (names.next()) |arch| try args.append(allocator, arch);
    }
    const updates = options.metadata.updates;
    const trusted = try std.mem.join(allocator, ",", updates.public_keys);
    defer allocator.free(trusted);
    const keys = try std.mem.concat(allocator, u8, &.{ updates.public_key orelse return error.InvalidUpdates, if (trusted.len != 0) "," else "", trusted });
    defer allocator.free(keys);
    try writeFile(dir, io, "Contents/Resources/native-update.keys", keys);
    if (!runArchiveCommand(io, args.items, null)) return error.UpdateHelperBuildFailed;
}

pub fn createMacosApp(allocator: std.mem.Allocator, io: std.Io, options: PackageOptions) !PackageStats {
    const target = try packageFileTarget(io, options, .macos);
    const minimum = manifest_tool.macos_version.resolve(options.metadata.macos_minimum, options.web_engine == .chromium) catch |err| {
        std.debug.print("error: {s}\n", .{manifest_tool.macos_version.message(err)});
        return err;
    };
    var version_buffer: [32]u8 = undefined;
    const minimum_text = try std.fmt.bufPrint(&version_buffer, "{f}", .{minimum});
    const executable_name = std.fs.path.basename(options.metadata.name);
    const info_plist = try packagedMacosInfoPlist(allocator, io, options, executable_name, minimum_text);
    defer allocator.free(info_plist);
    var cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, options.output_path);
    var package_dir = try cwd.openDir(io, options.output_path, .{});
    defer package_dir.close(io);
    try package_dir.createDirPath(io, "Contents/MacOS");
    try package_dir.createDirPath(io, "Contents/Resources");

    if (options.binary_path) |binary_path| {
        const executable_subpath = try std.fmt.allocPrint(allocator, "Contents/MacOS/{s}", .{executable_name});
        defer allocator.free(executable_subpath);
        try copyFileToDir(allocator, io, package_dir, binary_path, executable_subpath);
        try makeExecutable(package_dir, io, executable_subpath);
    } else {
        try writeFile(package_dir, io, "Contents/MacOS/README.txt", "No app binary was supplied for this local package.\n");
    }
    if (options.service_binary_path) |service_binary_path| {
        const service_subpath = try std.fmt.allocPrint(allocator, "Contents/MacOS/{s}_services", .{executable_name});
        defer allocator.free(service_subpath);
        try copyFileToDir(allocator, io, package_dir, service_binary_path, service_subpath);
        try makeExecutable(package_dir, io, service_subpath);
    }

    const plan = resolveIconPlan(options.metadata);
    try writeFile(package_dir, io, "Contents/PkgInfo", "APPL????");
    try writeFile(package_dir, io, "Contents/Resources/README.txt", "Unsigned local Native SDK macOS app bundle.\n");
    const bundle_stats = if (plan.composer) |path|
        try bundleComposerResources(allocator, io, package_dir, options, path, plan.prebuilt_icns, info_plist, minimum_text)
    else blk: {
        const assets_output = try macosAssetOutputPath(allocator, options.output_path, options);
        defer allocator.free(assets_output);
        try removePreviousComposerCatalog(allocator, io, package_dir);
        try writeFile(package_dir, io, "Contents/Info.plist", info_plist);
        const stats = try assets_tool.bundle(allocator, io, options.assets_dir, assets_output);
        try copyMacosIcon(allocator, io, package_dir, plan);
        break :blk stats;
    };
    try copyMacosDocumentIcons(allocator, io, package_dir, options.metadata);
    try writeReport(allocator, package_dir, io, "Contents/Resources/package-manifest.zon", options, executable_name, bundle_stats.asset_count, null);
    if (options.web_engine == .chromium) {
        try cef.ensureLayout(io, options.cef_dir);
        try copyMacosCefRuntime(allocator, io, package_dir, options.cef_dir);
    }
    try packageUpdateHelper(allocator, io, package_dir, options);
    try copyPackageFiles(allocator, io, package_dir, options, target);
    // Chromium checks the running bundle against a reserialized XML1
    // Info.plist. Seal those exact bytes, including any actool additions.
    if (@import("builtin").os.tag == .macos and
        !runArchiveCommand(io, &.{ "/usr/bin/plutil", "-convert", "xml1", "Contents/Info.plist" }, options.output_path))
    {
        return error.InvalidPlist;
    }
    const signing_verified = try runSigning(allocator, io, package_dir, options);

    return .{
        .path = options.output_path,
        .artifact_name = std.fs.path.basename(options.output_path),
        .target = .macos,
        .signing_mode = options.signing.mode,
        .signing_verified = signing_verified,
        .asset_count = bundle_stats.asset_count,
        .web_engine = options.web_engine,
        .web_layer = webLayerFor(options),
    };
}

fn createDesktopArtifact(allocator: std.mem.Allocator, io: std.Io, options: PackageOptions) !PackageStats {
    const target = try packageFileTarget(io, options, if (options.target == .windows) .windows else .linux);
    var cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, options.output_path);
    var dir = try cwd.openDir(io, options.output_path, .{});
    defer dir.close(io);
    try dir.createDirPath(io, "bin");
    try dir.createDirPath(io, "resources");

    const executable_name = if (options.target == .windows)
        try std.fmt.allocPrint(allocator, "{s}.exe", .{options.metadata.name})
    else
        try allocator.dupe(u8, options.metadata.name);
    defer allocator.free(executable_name);

    // Native-only apps ship no WebView2 loader: their host was compiled
    // without the embedded web layer, so the loader would be dead bytes
    // pretending the app can spawn a webview.
    const wants_webview2_loader = options.target == .windows and options.web_engine == .system and webLayerFor(options).enabled;
    // The package-time half of the web-layer audit (the build-time half
    // is tools/audit_web_layer.zig): a Windows exe that references
    // WebView2Loader.dll was compiled WITH the embedded web layer, so
    // packaging it loaderless ships an app whose every webview call
    // fails at runtime. Refuse the mismatch and teach the fix — this
    // catches exes built under an override the packaging decision never
    // saw (a stale zig-out binary, a hand-supplied --binary).
    if (options.target == .windows and !wants_webview2_loader) {
        if (options.binary_path) |binary_path| {
            if (try peReferencesWebView2Loader(allocator, io, binary_path)) {
                std.debug.print("error: {s} references WebView2Loader.dll but this package ships no web layer, so its webviews would fail to spawn - the exe was built with the embedded web layer (for example `zig build -Dweb-layer=include`)\n" ++
                    "  package with `--web-layer include`, or rebuild the binary to match the packaging decision\n", .{binary_path});
                return error.WebViewLayerMismatch;
            }
        }
    }
    // The Linux twin of that guard (the build-time half is the ELF scan
    // in tools/audit_web_layer.zig): an executable that links WebKitGTK
    // was compiled WITH the embedded web layer, so packaging it under a
    // native-only decision ships an app that still demands libwebkitgtk
    // on every user machine while its webviews would fail to spawn.
    if (options.target == .linux and options.web_engine == .system and !webLayerFor(options).enabled) {
        if (options.binary_path) |binary_path| {
            if (try elfReferencesWebKitGtk(allocator, io, binary_path)) {
                std.debug.print("error: {s} references WebKitGTK but this package ships no web layer, so its webviews would fail to spawn - the binary was built with the embedded web layer (for example `zig build -Dweb-layer=include`)\n" ++
                    "  package with `--web-layer include`, or rebuild the binary to match the packaging decision\n", .{binary_path});
                return error.WebViewLayerMismatch;
            }
        }
    }
    // The subsystem posture check: `native build` produces GUI-subsystem
    // release exes on Windows, so a console-subsystem exe here is a stale
    // zig-out binary or a hand-supplied --binary — packaged as-is it
    // flashes a terminal window behind the app on every launch. Warn and
    // carry the truth in the stats/report; the package still builds
    // (the app works, it just looks unfinished). Null means the check
    // never ran: a non-Windows target, or no binary to probe.
    const windows_subsystem: ?WindowsSubsystem = if (options.target == .windows)
        if (options.binary_path) |binary_path| try peSubsystemVerdictAtPath(allocator, io, binary_path) else null
    else
        null;
    if (windows_subsystem == .console) {
        std.debug.print("warning[package.console-subsystem]: {s} is a console-subsystem exe, so a terminal window will open behind the app on every launch\n" ++
            "  rebuild with `native build` (release exes are GUI-subsystem) or pass a GUI-subsystem --binary\n", .{options.binary_path.?});
    }
    if (options.binary_path) |binary_path| {
        const binary_subpath = try std.fmt.allocPrint(allocator, "bin/{s}", .{executable_name});
        defer allocator.free(binary_subpath);
        try copyFileToDir(allocator, io, dir, binary_path, binary_subpath);
        if (wants_webview2_loader) {
            try copyWindowsWebView2Loader(allocator, io, dir, options, binary_path);
        }
    } else if (wants_webview2_loader) {
        try writeFile(dir, io, "bin/README.txt", "Build the app binary separately and place it here for this target, together with the WebView2Loader.dll for its architecture (vendored in the SDK under third_party/webview2/).\n");
    } else {
        try writeFile(dir, io, "bin/README.txt", "Build the app binary separately and place it here for this target.\n");
    }
    if (options.service_binary_path) |service_binary_path| {
        const service_suffix: []const u8 = if (options.target == .windows) ".exe" else "";
        const service_subpath = try std.fmt.allocPrint(allocator, "bin/{s}_services{s}", .{ options.metadata.name, service_suffix });
        defer allocator.free(service_subpath);
        try copyFileToDir(allocator, io, dir, service_binary_path, service_subpath);
        try makeExecutable(dir, io, service_subpath);
    }

    const assets_output = try desktopAssetOutputPath(allocator, options);
    defer allocator.free(assets_output);
    const bundle_stats = try assets_tool.bundle(allocator, io, options.assets_dir, assets_output);
    try writeFile(dir, io, "README.txt", artifactReadme(options.target));
    if (options.target == .linux) {
        try dir.createDirPath(io, "share/applications");
        try dir.createDirPath(io, "share/icons");
        const desktop_entry = try linuxDesktopEntry(allocator, options.metadata);
        defer allocator.free(desktop_entry);
        // Named after the bundle id, which is also the GApplication id the
        // GTK host gives its windows: GNOME Shell matches windows to
        // `<app-id>.desktop` for their name and icon, and notifications
        // through their desktop-entry hint.
        const desktop_path = try std.fmt.allocPrint(allocator, "share/applications/{s}.desktop", .{options.metadata.id});
        defer allocator.free(desktop_path);
        try writeFile(dir, io, desktop_path, desktop_entry);
        if (options.metadata.file_associations.len > 0) {
            try dir.createDirPath(io, "share/mime/packages");
            const mime_info = try linuxMimeInfo(allocator, options.metadata);
            defer allocator.free(mime_info);
            const mime_path = try std.fmt.allocPrint(allocator, "share/mime/packages/{s}.xml", .{options.metadata.name});
            defer allocator.free(mime_path);
            try writeFile(dir, io, mime_path, mime_info);
        }
        try writeLinuxIcons(allocator, io, dir, options.metadata);
    } else if (options.target == .windows) {
        try writeWindowsIcon(allocator, io, dir, options.metadata);
        if (hasRegistrationMetadata(options.metadata)) {
            try dir.createDirPath(io, "install");
            const registry_script = try windowsRegistrationScript(allocator, options.metadata, executable_name);
            defer allocator.free(registry_script);
            try writeFile(dir, io, "install/register-file-types.ps1", registry_script);
        }
    }
    if (options.web_engine == .chromium) {
        const cef_platform = cefPlatformForTarget(options.target) orelse return error.UnsupportedWebEngine;
        try cef.ensureLayoutFor(io, cef_platform, options.cef_dir);
        try copyDesktopCefRuntime(allocator, io, dir, options.target, options.cef_dir);
    }
    try writeReport(allocator, dir, io, "package-manifest.zon", options, executable_name, bundle_stats.asset_count, windows_subsystem);
    try copyPackageFiles(allocator, io, dir, options, target);
    // Signed once, before the ZIP, the update archive or the installer is
    // built from the directory, so they all carry the same signed files.
    if (options.target == .windows) {
        try windows_signing.signArtifact(allocator, io, .{
            .artifact_dir = options.output_path,
            .metadata = options.metadata,
            .executable = executable_name,
            .target = target,
            .project_dir = options.project_dir,
            .no_sign = options.no_sign,
        });
    }
    return .{ .path = options.output_path, .artifact_name = std.fs.path.basename(options.output_path), .target = options.target, .asset_count = bundle_stats.asset_count, .web_engine = options.web_engine, .web_layer = webLayerFor(options), .windows_subsystem = windows_subsystem };
}

/// The iOS host tier: a COMPLETE Xcode project the user never edits —
/// the toolkit-owned UIKit host sources, the generated Info.plist and
/// asset catalog, the bundled app assets, and the embed static library,
/// tied together by a deterministic project file (xcodeproj.zig) so
/// `xcodebuild archive` works with zero edits. Everything app-specific
/// comes from app.zon. Code signing stays manual, like macOS
/// notarization.
fn createIosArtifact(allocator: std.mem.Allocator, io: std.Io, options: PackageOptions) !PackageStats {
    var cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, options.output_path);
    var dir = try cwd.openDir(io, options.output_path, .{});
    defer dir.close(io);

    // iOS bundle identifiers allow only alphanumerics, hyphens, and
    // periods; underscores in app.zon ids normalize to hyphens (the
    // mirror of the Android hyphen-to-underscore mapping).
    const bundle_id = try ios_tool.bundleIdAlloc(allocator, options.metadata.id);
    defer allocator.free(bundle_id);
    const project = xcodeproj_tool.ProjectModel{
        .name = options.metadata.name,
        .bundle_id = bundle_id,
        .version = options.metadata.version,
    };

    // The project file and its shared scheme (headless xcodebuild needs
    // an on-disk scheme; Xcode only auto-creates them interactively).
    const project_dir = try std.fmt.allocPrint(allocator, "{s}.xcodeproj", .{options.metadata.name});
    defer allocator.free(project_dir);
    const schemes_dir = try std.fmt.allocPrint(allocator, "{s}/xcshareddata/xcschemes", .{project_dir});
    defer allocator.free(schemes_dir);
    try dir.createDirPath(io, schemes_dir);
    const pbxproj = try xcodeproj_tool.pbxprojAlloc(allocator, project);
    defer allocator.free(pbxproj);
    const pbxproj_path = try std.fmt.allocPrint(allocator, "{s}/project.pbxproj", .{project_dir});
    defer allocator.free(pbxproj_path);
    try writeFile(dir, io, pbxproj_path, pbxproj);
    const scheme = try xcodeproj_tool.schemeAlloc(allocator, project);
    defer allocator.free(scheme);
    const scheme_path = try std.fmt.allocPrint(allocator, "{s}/{s}.xcscheme", .{ schemes_dir, options.metadata.name });
    defer allocator.free(scheme_path);
    try writeFile(dir, io, scheme_path, scheme);

    // The toolkit host sources and the app.zon-derived Info.plist.
    try dir.createDirPath(io, "Host");
    try writeFile(dir, io, "Host/" ++ ios_tool.host_source_name, ios_tool.host_source);
    try writeFile(dir, io, "Host/" ++ ios_tool.host_header_name, ios_tool.host_header);
    try writeFile(dir, io, "Host/" ++ ios_tool.host_image_fit_header_name, ios_tool.host_image_fit_header);
    const info_plist = try ios_tool.infoPlistAlloc(allocator, options.metadata);
    defer allocator.free(info_plist);
    try writeFile(dir, io, "Host/Info.plist", info_plist);

    // App icon (single-source pipeline) and bundled assets. The bundled
    // folder is named "Assets", NOT "Resources": a bundle-root directory
    // named Resources makes CFBundle read the .app as a deep
    // (macOS-layout) bundle, and xcodebuild's archive stamping then fails
    // to find the Info.plist ("Archive Missing Bundle Identifier").
    try writeIosIcon(allocator, io, dir, options.metadata);
    const assets_output = try assetOutputPath(allocator, options.output_path, "Assets", options);
    defer allocator.free(assets_output);
    const bundle_stats = try assets_tool.bundle(allocator, io, options.assets_dir, assets_output);

    // The app's embed static library (device arm64 slice — built by the
    // CLI before packaging, or passed via --binary).
    try dir.createDirPath(io, "Libraries");
    if (options.binary_path) |binary_path| try copyFileToDir(allocator, io, dir, binary_path, "Libraries/libnative-sdk.a");

    const readme = try iosProjectReadme(allocator, options.metadata);
    defer allocator.free(readme);
    try writeFile(dir, io, "README.md", readme);
    try writeReport(allocator, dir, io, "package-manifest.zon", options, "libnative-sdk.a", bundle_stats.asset_count, null);
    return .{ .path = options.output_path, .artifact_name = std.fs.path.basename(options.output_path), .target = .ios, .asset_count = bundle_stats.asset_count, .web_engine = options.web_engine, .web_layer = webLayerFor(options) };
}

fn iosProjectReadme(allocator: std.mem.Allocator, metadata: manifest_tool.Metadata) ![]const u8 {
    return std.fmt.allocPrint(allocator,
        \\# {s} — iOS host project
        \\
        \\Generated by `native package --target ios`. Everything here is toolkit-owned output derived from app.zon — regenerate instead of editing.
        \\
        \\- `{s}.xcodeproj` — deterministic project with a shared scheme; `xcodebuild -scheme {s} archive` works with zero edits (for an unsigned verification pass add `CODE_SIGNING_ALLOWED=NO`).
        \\- `Host/` — the toolkit UIKit host (canvas presentation, touch/keyboard/IME, safe areas) and the generated Info.plist.
        \\- `Libraries/libnative-sdk.a` — the app compiled as the embed static library (device arm64 slice). The simulator loop is `native dev --target ios`, which rebuilds the library for the simulator.
        \\- `Assets.xcassets`, `Assets/` — the app icon rendered from the single-source icon pipeline, and the bundled app assets.
        \\
        \\Code signing stays manual, like macOS notarization: open the project once in Xcode to pick a team, or pass `DEVELOPMENT_TEAM=<id> CODE_SIGN_IDENTITY="Apple Development"` to xcodebuild.
        \\
    , .{ metadata.displayName(), metadata.name, metadata.name });
}

/// The Android host tier: a COMPLETE generated host project the user
/// never edits — the toolkit-owned host sources, the app.zon-derived
/// AndroidManifest.xml, launcher icons, the bundled app assets, and the
/// embed static library — plus the assembled debug APK when the Android
/// SDK/NDK toolchain is present. The APK assembles directly with the
/// SDK's build tools (aapt2/javac/d8/zipalign/apksigner; see
/// android.zig for the rationale). Store signing keys stay manual, like
/// macOS notarization.
fn createAndroidArtifact(allocator: std.mem.Allocator, io: std.Io, options: PackageOptions) !PackageStats {
    var cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, options.output_path);
    var dir = try cwd.openDir(io, options.output_path, .{});
    defer dir.close(io);

    // The toolkit host sources and the app.zon-derived manifest.
    try dir.createDirPath(io, "Host");
    try writeFile(dir, io, "Host/" ++ android_tool.host_activity_name, android_tool.host_activity_source);
    try writeFile(dir, io, "Host/" ++ android_tool.host_bridge_name, android_tool.host_bridge_source);
    try writeFile(dir, io, "Host/" ++ android_tool.host_header_name, android_tool.host_header);
    const manifest = try android_tool.manifestAlloc(allocator, options.metadata, true);
    defer allocator.free(manifest);
    try writeFile(dir, io, "AndroidManifest.xml", manifest);

    // Launcher icons (single-source pipeline, default fallback so the
    // manifest's @mipmap reference always resolves) and bundled assets
    // in the layout the host mirrors onto the device at first launch.
    try writeAndroidIcons(allocator, io, dir, options.metadata);
    const res_path = try std.fs.path.join(allocator, &.{ options.output_path, "res" });
    defer allocator.free(res_path);
    try android_tool.writeHostResources(io, res_path);
    const assets_output = try assetOutputPath(allocator, options.output_path, "assets/native-sdk", options);
    defer allocator.free(assets_output);
    const bundle_stats = try assets_tool.bundle(allocator, io, options.assets_dir, assets_output);

    // The app's embed static library (aarch64-linux-android — built by
    // the CLI before packaging, or passed via --binary).
    try dir.createDirPath(io, "Libraries");
    if (options.binary_path) |binary_path| try copyFileToDir(allocator, io, dir, binary_path, "Libraries/libnative-sdk.a");

    const readme = try androidProjectReadme(allocator, options.metadata);
    defer allocator.free(readme);
    try writeFile(dir, io, "README.md", readme);
    try writeReport(allocator, dir, io, "package-manifest.zon", options, "libnative-sdk.a", bundle_stats.asset_count, null);

    var artifact_name: []const u8 = std.fs.path.basename(options.output_path);
    if (try assembleAndroidApk(allocator, io, options)) |apk_name| {
        artifact_name = apk_name;
    }
    return .{ .path = options.output_path, .artifact_name = artifact_name, .target = .android, .asset_count = bundle_stats.asset_count, .web_engine = options.web_engine, .web_layer = webLayerFor(options) };
}

/// Assemble the debug APK inside the generated project when the caller
/// supplied an environment to probe and the Android toolchain + a JDK
/// are installed. Returns the APK file name, or null when assembly was
/// skipped (with the reason printed — never silently).
fn assembleAndroidApk(allocator: std.mem.Allocator, io: std.Io, options: PackageOptions) !?[]const u8 {
    const env_map = options.env_map orelse {
        std.debug.print("native (android): project emitted without the debug APK (no environment to locate the Android toolchain in this context)\n", .{});
        return null;
    };
    const binary_path = options.binary_path orelse {
        std.debug.print("native (android): project emitted without the debug APK (no embed library was built or passed via --binary)\n", .{});
        return null;
    };
    const tc = (try android_tool.findToolchain(allocator, io, env_map)) orelse return null;
    defer tc.deinit(allocator);
    const java = (try android_tool.resolveJavaAlloc(allocator, io, env_map)) orelse {
        std.debug.print("native (android): project emitted without the debug APK (no JDK found - set JAVA_HOME)\n", .{});
        return null;
    };
    defer allocator.free(java);

    const host_dir = try std.fs.path.join(allocator, &.{ options.output_path, "Host" });
    defer allocator.free(host_dir);
    const work_dir = try std.fs.path.join(allocator, &.{ options.output_path, "build" });
    defer allocator.free(work_dir);
    const so_path = try std.fs.path.join(allocator, &.{ options.output_path, "build-libnative_sdk_host.so" });
    defer allocator.free(so_path);
    const manifest_path = try std.fs.path.join(allocator, &.{ options.output_path, "AndroidManifest.xml" });
    defer allocator.free(manifest_path);
    const res_dir = try std.fs.path.join(allocator, &.{ options.output_path, "res" });
    defer allocator.free(res_dir);
    const assets_dir = try std.fs.path.join(allocator, &.{ options.output_path, "assets", "native-sdk" });
    defer allocator.free(assets_dir);
    const apk_name = try std.fmt.allocPrint(allocator, "{s}-debug.apk", .{options.metadata.name});
    errdefer allocator.free(apk_name);
    const out_apk = try std.fs.path.join(allocator, &.{ options.output_path, apk_name });
    defer allocator.free(out_apk);
    const keystore_path = try android_tool.debugKeystorePathAlloc(allocator, env_map);
    defer allocator.free(keystore_path);

    std.debug.print("native (android): compiling the toolkit host library ({s})\n", .{android_tool.clang_target});
    try android_tool.compileHostLibrary(allocator, io, &tc, host_dir, binary_path, so_path);
    std.debug.print("native (android): assembling {s}\n", .{out_apk});
    try android_tool.assembleApk(allocator, io, .{
        .toolchain = &tc,
        .java = java,
        .work_dir = work_dir,
        .manifest_path = manifest_path,
        .host_dir = host_dir,
        .so_path = so_path,
        .res_dir = res_dir,
        .assets_dir = assets_dir,
        .keystore_path = keystore_path,
        .out_apk = out_apk,
    });
    // The intermediates served their purpose; the .so is preserved in
    // the APK itself.
    std.Io.Dir.cwd().deleteTree(io, work_dir) catch {};
    std.Io.Dir.cwd().deleteFile(io, so_path) catch {};
    return apk_name;
}

fn androidProjectReadme(allocator: std.mem.Allocator, metadata: manifest_tool.Metadata) ![]const u8 {
    return std.fmt.allocPrint(allocator,
        \\# {s} — Android host project
        \\
        \\Generated by `native package --target android`. Everything here is toolkit-owned output derived from app.zon — regenerate instead of editing.
        \\
        \\- `{s}-debug.apk` — the debug-signed APK, assembled directly with the Android SDK build tools (aapt2, javac, d8, zipalign, apksigner) and the NDK compiler when they are installed; rerun `native package --target android` after installing them if it is missing.
        \\- `Host/` — the toolkit Android host: the activity (canvas presentation, touch/keyboard/IME, safe areas, Paint text measurement) and the JNI bridge over the embed C ABI.
        \\- `AndroidManifest.xml`, `res/` — the app.zon-derived manifest and the launcher icons rendered from the single-source icon pipeline.
        \\- `assets/native-sdk/` — the bundled app assets, mirrored into the app's files directory at first launch.
        \\- `Libraries/libnative-sdk.a` — the app compiled as the embed static library (aarch64-linux-android). The device loop is `native dev --target android`, which rebuilds the library in Debug.
        \\
        \\The APK is debug-signed with the per-user toolkit keystore (~/.native/android/debug.keystore) for installs via `adb install`. Store distribution (Play upload keys, app bundles) stays a manual step, like macOS notarization.
        \\
    , .{ metadata.displayName(), metadata.name });
}

fn writeFile(dir: std.Io.Dir, io: std.Io, path: []const u8, bytes: []const u8) !void {
    try dir.writeFile(io, .{ .sub_path = path, .data = bytes });
}

fn assetOutputPath(allocator: std.mem.Allocator, output_path: []const u8, resources_subpath: []const u8, options: PackageOptions) ![]const u8 {
    if (options.frontend) |frontend| {
        return std.fs.path.join(allocator, &.{ output_path, resources_subpath, frontend.dist });
    }
    return std.fs.path.join(allocator, &.{ output_path, resources_subpath });
}

/// Where the macOS bundle carries the app's assets. Frontend apps keep
/// the established Resources/<dist> layout their webview asset root
/// resolves against. Everything else mirrors the asset directory at its
/// app-relative path — Resources/assets by default — so a relative asset
/// path the app uses at runtime ("assets/music/track.mp3") names the
/// same file inside the bundle that it names in a dev run: the packaged
/// generated runner and macOS host resolve relative asset paths against
/// Resources. An absolute or parent-escaping --assets directory has no
/// app-relative meaning a packaged process could resolve, so it keeps the
/// flat Resources layout.
fn macosAssetOutputPath(allocator: std.mem.Allocator, output_path: []const u8, options: PackageOptions) ![]const u8 {
    if (options.frontend != null) return assetOutputPath(allocator, output_path, "Contents/Resources", options);
    if (appRelativeAssetSubpath(options.assets_dir)) |subpath| {
        return std.fs.path.join(allocator, &.{ output_path, "Contents/Resources", subpath });
    }
    return std.fs.path.join(allocator, &.{ output_path, "Contents/Resources" });
}

/// Where a Windows or Linux artifact carries the app's assets: the macOS
/// bundle's layout (macosAssetOutputPath) under resources/. The packaged
/// runner and the Windows and Linux hosts resolve relative asset paths
/// (and a relative WebView asset root) against the resources/ directory
/// beside the executable's bin/, so a relative path the app reads
/// ("assets/fonts/mono.ttf") names the same file it names in a dev run.
fn desktopAssetOutputPath(allocator: std.mem.Allocator, options: PackageOptions) ![]const u8 {
    if (options.frontend != null) return assetOutputPath(allocator, options.output_path, "resources", options);
    if (appRelativeAssetSubpath(options.assets_dir)) |subpath| {
        return std.fs.path.join(allocator, &.{ options.output_path, "resources", subpath });
    }
    return std.fs.path.join(allocator, &.{ options.output_path, "resources" });
}

/// The asset directory as an app-relative bundle subpath, or null when
/// it cannot honestly be one (empty, ".", absolute, or escaping the app
/// root through a ".." segment).
fn appRelativeAssetSubpath(assets_dir: []const u8) ?[]const u8 {
    if (assets_dir.len == 0 or std.fs.path.isAbsolute(assets_dir)) return null;
    var segments = std.mem.tokenizeAny(u8, assets_dir, "/\\");
    var has_component = false;
    while (segments.next()) |segment| {
        if (std.mem.eql(u8, segment, "..")) return null;
        if (!std.mem.eql(u8, segment, ".")) has_component = true;
    }
    if (!has_component) return null;
    return assets_dir;
}

const macos_catalog_icon = "AppIcon";

/// A package may reuse an existing .app. Identify the packager's catalog
/// before replacing Info.plist, so an unrelated Assets.car survives and
/// the current asset tree can still supply its own catalog afterward.
fn removePreviousComposerCatalog(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !void {
    const catalog = "Contents/Resources/Assets.car";
    dir.access(io, catalog, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    const previous_plist = dir.readFileAlloc(io, "Contents/Info.plist", allocator, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer allocator.free(previous_plist);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const previous = xml_plist.parse(arena.allocator(), previous_plist) catch return;
    const icon = previous.getString("CFBundleIconName") orelse return;
    if (!std.mem.eql(u8, icon, macos_catalog_icon)) return;
    dir.deleteFile(io, catalog) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

const managed_plist_fields = std.StaticStringMap([]const u8).initComptime(.{
    .{ "CFBundleIdentifier", "id" },
    .{ "CFBundleName", "display_name" },
    .{ "CFBundleDisplayName", "display_name" },
    .{ "CFBundleExecutable", "name" },
    .{ "CFBundleIconFile", "icons" },
    .{ "CFBundleIconName", "icons" },
    .{ "LSMinimumSystemVersion", "minimum_os_version.macos" },
    .{ "CFBundleShortVersionString", "version" },
    .{ "CFBundleVersion", "version" },
    .{ "LSUIElement", "dock_visible" },
    .{ "NSHumanReadableCopyright", "description" },
    .{ "CFBundleDocumentTypes", "file_associations" },
    .{ "CFBundleURLTypes", "url_schemes" },
});

fn readXmlPlist(arena: std.mem.Allocator, io: std.Io, path: []const u8) !xml_plist.Dictionary {
    const source = readPath(arena, io, path) catch |err| {
        std.debug.print("error: could not read plist '{s}' ({t})\n", .{ path, err });
        return err;
    };
    return parseXmlPlist(arena, path, source);
}

fn parseXmlPlist(arena: std.mem.Allocator, path: []const u8, source: []const u8) !xml_plist.Dictionary {
    return xml_plist.parse(arena, source) catch |err| {
        switch (err) {
            error.BinaryPlist => std.debug.print("error: binary plist '{s}'; convert it with plutil -convert xml1 \"{s}\"\n", .{ path, path }),
            error.DuplicatePlistKey => std.debug.print("error: duplicate dictionary key in '{s}'\n", .{path}),
            error.InvalidPlist => std.debug.print("error: '{s}' must be an XML plist with a dictionary root\n", .{path}),
            error.OutOfMemory => {},
        }
        return err;
    };
}

fn packagedMacosInfoPlist(allocator: std.mem.Allocator, io: std.Io, options: PackageOptions, executable_name: []const u8, minimum: []const u8) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var custom: xml_plist.Dictionary = .{};
    if (options.metadata.macos_info_plist) |relative| {
        const path = try std.fs.path.join(arena.allocator(), &.{ options.project_dir, relative });
        custom = try readXmlPlist(arena.allocator(), io, path);
        for (custom.keys.keys()) |key| {
            if (managed_plist_fields.get(key)) |field| {
                std.debug.print("error: '{s}' sets {s}; set '{s}' in the manifest instead\n", .{ path, key, field });
                return error.ManagedInfoPlistKey;
            }
            if (std.mem.eql(u8, key, "CFBundlePackageType")) {
                std.debug.print("error: '{s}' sets CFBundlePackageType, which the SDK fixes to APPL\n", .{path});
                return error.ManagedInfoPlistKey;
            }
        }
    }
    return macosInfoPlist(allocator, options.metadata, executable_name, minimum, custom);
}

fn macosInfoPlist(allocator: std.mem.Allocator, metadata: manifest_tool.Metadata, executable_name: []const u8, macos_minimum_version: []const u8, custom: xml_plist.Dictionary) ![]const u8 {
    const plan = resolveIconPlan(metadata);
    const icon_name = if (plan.prebuilt_icns) |path| std.fs.path.basename(path) else "AppIcon.icns";
    const catalog_key = if (plan.composer != null)
        "  <key>CFBundleIconName</key>\n  <string>" ++ macos_catalog_icon ++ "</string>\n"
    else
        "";
    const bundle_id = try xmlEscapeAlloc(allocator, metadata.id);
    defer allocator.free(bundle_id);
    const display_name = try xmlEscapeAlloc(allocator, metadata.displayName());
    defer allocator.free(display_name);
    const executable = try xmlEscapeAlloc(allocator, executable_name);
    defer allocator.free(executable);
    const icon = try xmlEscapeAlloc(allocator, icon_name);
    defer allocator.free(icon);
    const version = try xmlEscapeAlloc(allocator, metadata.version);
    defer allocator.free(version);
    const document_types = try macosDocumentTypes(allocator, metadata);
    defer allocator.free(document_types);
    const url_types = try macosUrlTypes(allocator, metadata);
    defer allocator.free(url_types);
    var privacy: std.Io.Writer.Allocating = .init(allocator);
    defer privacy.deinit();
    try macosPrivacy(metadata).write(&privacy.writer, false, custom.keys.keys());
    const launch_policy = if (!metadata.dock_visible)
        "  <key>LSUIElement</key>\n  <true/>\n"
    else
        "";
    // The About panel's bottom line in packaged bundles: the manifest
    // description rides NSHumanReadableCopyright, the plist key the
    // standard About panel renders as its footer text — the same line
    // dev runs pass to the panel directly.
    const about_line = try macosAboutLine(allocator, metadata);
    defer allocator.free(about_line);
    // CFBundleName is the SHORT user-visible name — the application
    // menu's title next to the Apple menu reads it — while
    // CFBundleDisplayName serves the Finder and longer surfaces. Both
    // carry the manifest display name so every user-facing surface
    // (menu bar, Dock, Gatekeeper prompts) agrees; the manifest `.name`
    // stays the executable's name, exactly like dev runs, whose host
    // titles the application menu with the display name too.
    return std.fmt.allocPrint(allocator,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\  <key>CFBundleIdentifier</key>
        \\  <string>{s}</string>
        \\  <key>CFBundleName</key>
        \\  <string>{s}</string>
        \\  <key>CFBundleDisplayName</key>
        \\  <string>{s}</string>
        \\  <key>CFBundleExecutable</key>
        \\  <string>{s}</string>
        \\  <key>CFBundleIconFile</key>
        \\  <string>{s}</string>
        \\{s}  <key>CFBundlePackageType</key>
        \\  <string>APPL</string>
        \\  <key>LSMinimumSystemVersion</key>
        \\  <string>{s}</string>
        \\  <key>CFBundleShortVersionString</key>
        \\  <string>{s}</string>
        \\  <key>CFBundleVersion</key>
        \\  <string>{s}</string>
        \\{s}{s}{s}{s}{s}{s}
        \\</dict>
        \\</plist>
        \\
    , .{ bundle_id, display_name, display_name, executable, icon, catalog_key, macos_minimum_version, version, version, launch_policy, about_line, privacy.written(), document_types, url_types, custom.entries });
}

fn metadataHasPermission(metadata: manifest_tool.Metadata, name: []const u8) bool {
    for (metadata.permissions) |permission| {
        if (std.mem.eql(u8, permission, name)) return true;
    }
    return false;
}

fn macosPrivacy(metadata: manifest_tool.Metadata) MacosPrivacy {
    return .{
        .display_name = metadata.displayName(),
        .web_camera = MacosPrivacy.webViewMayRequest(metadata.webview_permissions, metadata.security.webviews, "camera"),
        .web_microphone = MacosPrivacy.webViewMayRequest(metadata.webview_permissions, metadata.security.webviews, "microphone"),
        .microphone = metadataHasPermission(metadata, "microphone"),
        .system_audio = metadataHasPermission(metadata, "system_audio"),
    };
}

/// The optional NSHumanReadableCopyright entry (with trailing newline)
/// for the manifest description, or "" when the manifest has none.
fn macosAboutLine(allocator: std.mem.Allocator, metadata: manifest_tool.Metadata) ![]const u8 {
    const description = metadata.description orelse return try allocator.dupe(u8, "");
    const escaped = try xmlEscapeAlloc(allocator, description);
    defer allocator.free(escaped);
    return std.fmt.allocPrint(allocator, "  <key>NSHumanReadableCopyright</key>\n  <string>{s}</string>\n", .{escaped});
}

fn artifactSuffix(target: PackageTarget) []const u8 {
    return switch (target) {
        .macos => ".app",
        .windows, .linux, .ios, .android => "",
    };
}

fn artifactReadme(target: PackageTarget) []const u8 {
    return switch (target) {
        .windows => "Windows native-sdk artifact directory. Installer generation is future work.\n",
        .linux => "Linux native-sdk artifact directory. `native package --target linux --appimage` builds an AppImage from it; Flatpak and distribution packages are future work.\n",
        else => "native-sdk artifact directory.\n",
    };
}

// ---------------------------------------------------------------------------
// App icons: one square source image (assets/icon.png or assets/icon.svg
// in app.zon `.icons`) generates every platform's artifacts through the
// built-in pipeline (`app_icon`). A prebuilt container in `.icons` always
// wins untouched for its platform: `.icns` on macOS, `.ico` on Windows.
// On macOS a Composer source adds a layered asset catalog and supplies
// the legacy .icns unless the app has provided its own.
// ---------------------------------------------------------------------------

const IconPlan = app_icon_tool.IconPlan;

fn resolveIconPlan(metadata: manifest_tool.Metadata) IconPlan {
    return app_icon_tool.resolveIconPlan(metadata.icons);
}

/// Read and validate the icon source, printing the same teaching
/// diagnostics `native validate` produces. A missing file warns and
/// returns null (packaging falls back per platform); a file that exists
/// but is not a square PNG/supported SVG is an error.
fn loadIconSource(allocator: std.mem.Allocator, io: std.Io, path: []const u8, kind: app_icon_tool.SourceKind) !?app_icon_tool.Source {
    const bytes = readPath(allocator, io, path) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print("warning: app icon source {s} was not found; the artifact falls back to the default icon where one exists\n", .{path});
            return null;
        },
        else => return err,
    };
    defer allocator.free(bytes);
    switch (try app_icon_tool.loadSource(allocator, bytes, kind)) {
        .ok => |loaded| {
            if (kind == .png and loaded.width < app_icon_tool.min_recommended_source_size) {
                var buffer: [512]u8 = undefined;
                std.debug.print("{s}\n", .{app_icon_tool.formatSmallSourceMessage(&buffer, path, loaded.width, loaded.height)});
            }
            return loaded;
        },
        .issue => |issue| {
            var buffer: [512]u8 = undefined;
            const message = switch (issue) {
                .not_square => |dims| app_icon_tool.formatNotSquareMessage(&buffer, path, dims.width, dims.height),
                .unsupported => app_icon_tool.formatUnsupportedMessage(&buffer, path),
            };
            std.debug.print("error: {s}\n", .{message});
            return error.InvalidIconSource;
        },
    }
}

fn bundleComposerResources(
    allocator: std.mem.Allocator,
    io: std.Io,
    package_dir: std.Io.Dir,
    options: PackageOptions,
    path: []const u8,
    prebuilt: ?[]const u8,
    info_plist: []const u8,
    macos_minimum_version: []const u8,
) !assets_tool.BundleStats {
    if (@import("builtin").os.tag != .macos) {
        std.debug.print("error: packaging {s} for macOS requires a macOS host with Xcode 26 or later\n", .{path});
        return error.IconComposerRequiresMacos;
    }
    const source = try std.fs.path.join(allocator, &.{ options.project_dir, path });
    defer allocator.free(source);
    const legacy = if (prebuilt) |icns| try std.fs.path.join(allocator, &.{ options.project_dir, icns }) else "";
    defer if (prebuilt != null) allocator.free(legacy);

    // Keep the old plist and its resources together until actool has produced
    // both new files. Stage on the bundle volume so publication uses renames.
    var nonce: u64 = undefined;
    io.random(std.mem.asBytes(&nonce));
    var name_buffer: [48]u8 = undefined;
    const temp = try std.fmt.bufPrint(&name_buffer, "Contents/.native-icon-{x}", .{nonce});
    try package_dir.createDir(io, temp, .default_dir);
    var remove_stage = true;
    defer if (remove_stage) package_dir.deleteTree(io, temp) catch {};
    var stage = try package_dir.openDir(io, temp, .{});
    defer stage.close(io);
    try stage.writeFile(io, .{ .sub_path = "Info.plist", .data = info_plist });
    const destination = try package_dir.realPathFileAlloc(io, temp, allocator);
    defer allocator.free(destination);
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", @embedFile("compile_macos_icon.sh"), "compile-macos-icon", source, destination, macos_minimum_version, legacy, macos_catalog_icon },
        .environ_map = options.env_map,
        .stdin = .ignore,
    });
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) return error.IconComposerFailed;

    // Absolute --assets paths put user files at the root of Resources. Resolve
    // collisions in staging, including when the old plist uses a different ICNS.
    const assets_output = try macosAssetOutputPath(allocator, destination, options);
    defer allocator.free(assets_output);
    const stats = try assets_tool.bundle(allocator, io, options.assets_dir, assets_output);
    var incoming = try stage.openDir(io, "Contents/Resources", .{ .iterate = true });
    defer incoming.close(io);
    const icns = if (prebuilt) |file| std.fs.path.basename(file) else "AppIcon.icns";
    try stage.rename(icns, incoming, icns, io);
    try stage.rename("Assets.car", incoming, "Assets.car", io);
    try publishComposerResources(allocator, io, package_dir, stage, incoming, destination, &remove_stage);
    return stats;
}

fn publishComposerResources(
    allocator: std.mem.Allocator,
    io: std.Io,
    package_dir: std.Io.Dir,
    stage: std.Io.Dir,
    incoming: std.Io.Dir,
    stage_path: []const u8,
    remove_stage: *bool,
) !void {
    var resources = try package_dir.openDir(io, "Contents/Resources", .{});
    defer resources.close(io);
    try stage.createDir(io, "previous", .default_dir);
    var previous = try stage.openDir(io, "previous", .{});
    defer previous.close(io);

    // Collect the paths before moving files out of the directory being walked.
    const File = struct { path: []const u8, saved: bool = false };
    var files: std.ArrayList(File) = .empty;
    defer {
        for (files.items) |file| allocator.free(file.path);
        files.deinit(allocator);
    }
    var walker = try incoming.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        try files.ensureUnusedCapacity(allocator, 1);
        files.appendAssumeCapacity(.{ .path = try allocator.dupe(u8, entry.path) });
    }

    var touched: usize = 0;
    errdefer while (touched != 0) {
        touched -= 1;
        const file = files.items[touched];
        if (file.saved) {
            previous.rename(file.path, resources, file.path, io) catch |err| {
                remove_stage.* = false;
                std.debug.print("error: restoring {s} ({t}) - recover it from {s}/previous/{s}\n", .{ file.path, err, stage_path, file.path });
            };
        } else {
            resources.deleteFile(io, file.path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => std.debug.print("error: removing {s}: {t}\n", .{ file.path, err }),
            };
        }
    };
    for (files.items) |*file| {
        if (std.fs.path.dirname(file.path)) |parent| {
            try resources.createDirPath(io, parent);
            try previous.createDirPath(io, parent);
        }
        const stat = resources.statFile(io, file.path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (stat) |original| {
            if (original.kind == .directory) return error.IsDir;
            try resources.rename(file.path, previous, file.path, io);
            file.saved = true;
        }
        touched += 1;
        try incoming.rename(file.path, resources, file.path, io);
    }
    try stage.rename("Info.plist", package_dir, "Contents/Info.plist", io);
}

fn copyMacosIcon(allocator: std.mem.Allocator, io: std.Io, package_dir: std.Io.Dir, plan: IconPlan) !void {
    if (plan.prebuilt_icns) |path| {
        // Art-directed prebuilt .icns wins untouched.
        try copyMacosResourceIcon(allocator, io, package_dir, path, "configured app icon");
        return;
    }
    if (plan.source_path) |path| {
        if (try loadIconSource(allocator, io, path, plan.source_kind)) |loaded| {
            var source = loaded;
            defer source.deinit(allocator);
            const icns = app_icon_tool.buildIcns(allocator, &source) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    var buffer: [512]u8 = undefined;
                    std.debug.print("error: {s}\n", .{app_icon_tool.formatUnsupportedMessage(&buffer, path)});
                    return error.InvalidIconSource;
                },
            };
            defer allocator.free(icns);
            try writeFile(package_dir, io, "Contents/Resources/AppIcon.icns", icns);
            return;
        }
    }
    try writeFile(package_dir, io, "Contents/Resources/AppIcon.icns", default_icon_icns);
}

/// Linux: the hicolor-theme size set the desktop entry's `Icon=app-icon`
/// name resolves against, generated from the one source image.
fn writeLinuxIcons(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, metadata: manifest_tool.Metadata) !void {
    const plan = resolveIconPlan(metadata);
    const path = plan.source_path orelse {
        if (metadata.icons.len > 0) {
            std.debug.print("note: Linux icons generate from a square .png or .svg in app.zon .icons; a prebuilt .icns/.ico only serves macOS/Windows, so this artifact ships without one\n", .{});
        }
        return;
    };
    var source = (try loadIconSource(allocator, io, path, plan.source_kind)) orelse return;
    defer source.deinit(allocator);
    for (app_icon_tool.linux_sizes) |size| {
        const encoded = app_icon_tool.buildSquarePng(allocator, &source, size) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidIconSource,
        };
        defer allocator.free(encoded);
        const icon_dir = try std.fmt.allocPrint(allocator, "share/icons/hicolor/{d}x{d}/apps", .{ size, size });
        defer allocator.free(icon_dir);
        try dir.createDirPath(io, icon_dir);
        const icon_path = try std.fmt.allocPrint(allocator, "{s}/app-icon.png", .{icon_dir});
        defer allocator.free(icon_path);
        try writeFile(dir, io, icon_path, encoded);
    }
}

/// Windows: a multi-size `.ico` at the artifact root (square, unmasked).
/// A prebuilt `.ico` in `.icons` ships untouched.
fn writeWindowsIcon(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, metadata: manifest_tool.Metadata) !void {
    const plan = resolveIconPlan(metadata);
    if (plan.prebuilt_ico) |path| {
        copyFileToDir(allocator, io, dir, path, "app-icon.ico") catch {
            std.debug.print("warning: configured .ico {s} was not found; the Windows artifact ships without an icon\n", .{path});
        };
        return;
    }
    const path = plan.source_path orelse return;
    var source = (try loadIconSource(allocator, io, path, plan.source_kind)) orelse return;
    defer source.deinit(allocator);
    const ico = app_icon_tool.buildIco(allocator, &source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidIconSource,
    };
    defer allocator.free(ico);
    try writeFile(dir, io, "app-icon.ico", ico);
}

/// iOS: an asset-catalog icon set with the single 1024 universal image
/// modern toolchains take, dropped next to the host skeleton sources.
fn writeIosIcon(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, metadata: manifest_tool.Metadata) !void {
    const plan = resolveIconPlan(metadata);
    var source: app_icon_tool.Source = source: {
        if (plan.source_path) |path| {
            if (try loadIconSource(allocator, io, path, plan.source_kind)) |loaded| break :source loaded;
        }
        // No usable PNG/SVG source (an .icns-only manifest, or a missing
        // file): render the default icon — the generated Xcode project
        // references Assets.xcassets unconditionally, so the catalog must
        // always exist.
        switch (try app_icon_tool.loadSource(allocator, default_icon_png, .png)) {
            .ok => |loaded| break :source loaded,
            // The embedded default is a valid square PNG by construction
            // (`zig build generate-icon` regenerates it).
            .issue => unreachable,
        }
    };
    defer source.deinit(allocator);
    const encoded = app_icon_tool.buildSquarePng(allocator, &source, app_icon_tool.ios_icon_size) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidIconSource,
    };
    defer allocator.free(encoded);
    try dir.createDirPath(io, "Assets.xcassets/AppIcon.appiconset");
    try writeFile(dir, io, "Assets.xcassets/AppIcon.appiconset/AppIcon.png", encoded);
    try writeFile(dir, io, "Assets.xcassets/AppIcon.appiconset/Contents.json",
        \\{
        \\  "images" : [
        \\    {
        \\      "filename" : "AppIcon.png",
        \\      "idiom" : "universal",
        \\      "platform" : "ios",
        \\      "size" : "1024x1024"
        \\    }
        \\  ],
        \\  "info" : {
        \\    "author" : "native",
        \\    "version" : 1
        \\  }
        \\}
        \\
    );
}

/// Android: launcher mipmaps at the standard densities, falling back to
/// the SDK default icon so the generated manifest's @mipmap reference
/// always resolves — the Android mirror of writeIosIcon. (Adaptive icons
/// need two art-directed layers a single flat source cannot honestly
/// provide, so only the legacy launcher set is generated.)
fn writeAndroidIcons(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, metadata: manifest_tool.Metadata) !void {
    const plan = resolveIconPlan(metadata);
    var source: app_icon_tool.Source = source: {
        if (plan.source_path) |path| {
            if (try loadIconSource(allocator, io, path, plan.source_kind)) |loaded| break :source loaded;
        }
        switch (try app_icon_tool.loadSource(allocator, default_icon_png, .png)) {
            .ok => |loaded| break :source loaded,
            // The embedded default is a valid square PNG by construction
            // (`zig build generate-icon` regenerates it).
            .issue => unreachable,
        }
    };
    defer source.deinit(allocator);
    for (app_icon_tool.android_densities) |density| {
        const encoded = app_icon_tool.buildSquarePng(allocator, &source, density.size) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidIconSource,
        };
        defer allocator.free(encoded);
        const mipmap_dir = try std.fmt.allocPrint(allocator, "res/mipmap-{s}", .{density.name});
        defer allocator.free(mipmap_dir);
        try dir.createDirPath(io, mipmap_dir);
        const icon_path = try std.fmt.allocPrint(allocator, "{s}/ic_launcher.png", .{mipmap_dir});
        defer allocator.free(icon_path);
        try writeFile(dir, io, icon_path, encoded);
    }
}

fn copyMacosDocumentIcons(allocator: std.mem.Allocator, io: std.Io, package_dir: std.Io.Dir, metadata: manifest_tool.Metadata) !void {
    for (metadata.file_associations) |association| {
        const icon_path = association.icon orelse continue;
        try copyMacosResourceIcon(allocator, io, package_dir, icon_path, "configured document icon");
    }
}

fn copyMacosResourceIcon(allocator: std.mem.Allocator, io: std.Io, package_dir: std.Io.Dir, icon_path: []const u8, missing_label: []const u8) !void {
    const dest = try std.fmt.allocPrint(allocator, "Contents/Resources/{s}", .{std.fs.path.basename(icon_path)});
    defer allocator.free(dest);
    const icon_bytes = readPath(allocator, io, icon_path) catch |err| switch (err) {
        error.FileNotFound => {
            const placeholder = try std.fmt.allocPrint(allocator, "placeholder: {s} was not found; replace with a real macOS .icns before distributing\n", .{missing_label});
            defer allocator.free(placeholder);
            try writeFile(package_dir, io, dest, placeholder);
            return;
        },
        else => return err,
    };
    defer allocator.free(icon_bytes);
    if (!isValidIcns(icon_bytes)) {
        std.debug.print("warning: {s} does not appear to be a valid .icns file; replace before distributing\n", .{icon_path});
    }
    try writeFile(package_dir, io, dest, icon_bytes);
}

fn isValidIcns(bytes: []const u8) bool {
    if (bytes.len < 8) return false;
    return std.mem.eql(u8, bytes[0..4], "icns");
}

fn xmlEscapeAlloc(allocator: std.mem.Allocator, value: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try MacosPrivacy.writeEscaped(&out.writer, value);
    return out.toOwnedSlice();
}

fn desktopEntryEscapeAlloc(allocator: std.mem.Allocator, value: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (value) |ch| {
        switch (ch) {
            0...8, 11...12, 14...0x1f => return error.InvalidName,
            '\n', '\r', '\t' => try out.append(allocator, ' '),
            else => try out.append(allocator, ch),
        }
    }
    return out.toOwnedSlice(allocator);
}

fn desktopExecArgumentAlloc(allocator: std.mem.Allocator, value: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '"');
    for (value) |ch| {
        switch (ch) {
            0...0x1f => return error.InvalidName,
            '"', '\\', '`', '$' => {
                try out.append(allocator, '\\');
                try out.append(allocator, ch);
            },
            '%' => try out.appendSlice(allocator, "%%"),
            else => try out.append(allocator, ch),
        }
    }
    try out.append(allocator, '"');
    return out.toOwnedSlice(allocator);
}

fn zonStringAlloc(allocator: std.mem.Allocator, value: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '"');
    for (value) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0...8, 11...12, 14...0x1f => {
                const escaped = try std.fmt.allocPrint(allocator, "\\x{x:0>2}", .{ch});
                defer allocator.free(escaped);
                try out.appendSlice(allocator, escaped);
            },
            else => try out.append(allocator, ch),
        }
    }
    try out.append(allocator, '"');
    return out.toOwnedSlice(allocator);
}

/// The Windows system engine discovers the machine's WebView2 runtime
/// through WebView2Loader.dll, which the host loads from the executable's
/// directory — the vendored copy ships inside every packaged app. The
/// architecture comes from the packaged binary's PE header so an arm64
/// build gets the arm64 loader.
fn copyWindowsWebView2Loader(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, options: PackageOptions, binary_path: []const u8) !void {
    const framework_root = blk: {
        if (options.env_map) |env_map| {
            if (try buildgraph.resolveFrameworkRoot(allocator, io, env_map)) |root| break :blk root;
        } else if (try buildgraph.frameworkRootFromExecutable(allocator, io)) |root| {
            break :blk root;
        }
        return error.MissingFramework;
    };
    defer allocator.free(framework_root);
    const arch_dir: []const u8 = if (try peExecutableIsArm64(io, binary_path)) "arm64" else "x64";
    const loader_path = try std.fs.path.join(allocator, &.{ framework_root, "third_party", "webview2", arch_dir, "WebView2Loader.dll" });
    defer allocator.free(loader_path);
    try copyFileToDir(allocator, io, dir, loader_path, "bin/WebView2Loader.dll");
}

/// Whether a Windows executable carries the embedded web layer: the host
/// loads WebView2Loader.dll through LoadLibraryW, so the honest evidence
/// is the loader's name in the binary — stored as UTF-16 in a web build
/// and compiled out entirely (with the whole layer) in a native-only
/// build. The same probe as the build-time auditor
/// (tools/audit_web_layer.zig); a non-PE file proves nothing about the
/// layer, so it scans as false rather than refusing the package.
fn peReferencesWebView2Loader(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !bool {
    const bytes = try readPath(allocator, io, path);
    defer allocator.free(bytes);
    if (bytes.len < 0x40 or bytes[0] != 'M' or bytes[1] != 'Z') return false;
    const pe_offset: usize = std.mem.readInt(u32, bytes[0x3c..0x40], .little);
    if (pe_offset + 4 > bytes.len) return false;
    if (!std.mem.eql(u8, bytes[pe_offset..][0..4], "PE\x00\x00")) return false;
    const needle_ascii = "WebView2Loader.dll";
    var needle_wide: [needle_ascii.len * 2]u8 = undefined;
    for (needle_ascii, 0..) |ch, index| {
        needle_wide[index * 2] = ch;
        needle_wide[index * 2 + 1] = 0;
    }
    return std.mem.indexOf(u8, bytes, &needle_wide) != null or
        std.mem.indexOf(u8, bytes, needle_ascii) != null;
}

/// The Windows subsystem a PE executable declares (IMAGE_OPTIONAL_HEADER
/// Subsystem: 2 = GUI, 3 = console), or null when the file is not a PE
/// with an optional header large enough to say. The packaging check
/// reads this because a console-subsystem GUI app flashes a terminal
/// window behind itself on every launch — `native build` produces
/// GUI-subsystem release exes, so a console one here means a stale or
/// hand-built binary.
pub fn peSubsystem(bytes: []const u8) ?u16 {
    if (bytes.len < 0x40 or bytes[0] != 'M' or bytes[1] != 'Z') return null;
    const pe_offset: usize = std.mem.readInt(u32, bytes[0x3c..0x40], .little);
    if (pe_offset + 24 > bytes.len) return null;
    if (!std.mem.eql(u8, bytes[pe_offset..][0..4], "PE\x00\x00")) return null;
    const optional_size = std.mem.readInt(u16, bytes[pe_offset + 20 ..][0..2], .little);
    // Subsystem sits 68 bytes into the optional header (same offset in
    // PE32 and PE32+).
    if (optional_size < 70) return null;
    const subsystem_offset = pe_offset + 24 + 68;
    if (subsystem_offset + 2 > bytes.len) return null;
    return std.mem.readInt(u16, bytes[subsystem_offset..][0..2], .little);
}

const pe_subsystem_gui: u16 = 2;
const pe_subsystem_console: u16 = 3;

/// The farthest into a file a real executable's PE header is allowed to
/// start for the subsystem probe: linkers place `e_lfanew` right after
/// the DOS stub (well under a page), so an offset past this ceiling is
/// not a real Windows exe and proves nothing about the subsystem —
/// exactly like non-PE bytes.
const max_pe_header_offset: usize = 1024 * 1024;

/// The Subsystem field's distance past the PE signature: 24 header
/// bytes (signature + COFF), then 68 bytes into the optional header,
/// plus the field's own 2 bytes.
const pe_subsystem_span: usize = 24 + 70;

/// `peSubsystem` over a file, reading ONLY the headers: the DOS header
/// names where the PE header starts (`e_lfanew` at 0x3c), and the
/// Subsystem field sits a fixed `pe_subsystem_span` past that — so
/// `min(file size, e_lfanew + span)` bytes bound the read no matter how
/// large the executable is. The whole-file slurp this replaces
/// (`readPath`, capped at 128 MiB) allocated the entire binary to read
/// 2 bytes and silently skipped exes over its cap.
fn peSubsystemAtPath(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !?u16 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var read_buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buffer);
    var dos_header: [0x40]u8 = undefined;
    if (try reader.interface.readSliceShort(&dos_header) < dos_header.len) return null;
    if (dos_header[0] != 'M' or dos_header[1] != 'Z') return null;
    const pe_offset: usize = std.mem.readInt(u32, dos_header[0x3c..0x40], .little);
    if (pe_offset > max_pe_header_offset) return null;
    const bytes = try allocator.alloc(u8, pe_offset + pe_subsystem_span);
    defer allocator.free(bytes);
    @memcpy(bytes[0..dos_header.len], &dos_header);
    const rest = try reader.interface.readSliceShort(bytes[dos_header.len..]);
    return peSubsystem(bytes[0 .. dos_header.len + rest]);
}

/// The posture check's verdict over a file: only a parsed Subsystem of
/// GUI (2) or console (3) earns a named claim; everything else — a file
/// the parse proves non-PE or headerless, an unreadable file, or a
/// declared subsystem this check does not model (native, EFI, ...) —
/// is honestly `unknown`. OutOfMemory still propagates: an allocation
/// failure says nothing about the exe.
fn peSubsystemVerdictAtPath(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !WindowsSubsystem {
    const subsystem = peSubsystemAtPath(allocator, io, path) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .unknown,
    };
    return switch (subsystem orelse return .unknown) {
        pe_subsystem_gui => .gui,
        pe_subsystem_console => .console,
        else => .unknown,
    };
}

/// Whether a Linux executable carries the embedded web layer: the GTK
/// host links webkitgtk-6.0 directly, so the honest evidence is a
/// libwebkitgtk/libjavascriptcoregtk DT_NEEDED entry or a webkit_*/jsc_*
/// dynamic-symbol name — all removed by the WebKitGTK compile seam in a
/// native-only build. The same probe as the build-time auditor
/// (tools/audit_web_layer.zig), hand-rolled over the section headers;
/// a non-ELF file (or one this minimal parse cannot walk) proves
/// nothing about the layer, so it scans as false rather than refusing
/// the package.
fn elfReferencesWebKitGtk(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !bool {
    const bytes = try readPath(allocator, io, path);
    defer allocator.free(bytes);
    return elfBytesReferenceWebKitGtk(bytes);
}

fn elfBytesReferenceWebKitGtk(bytes: []const u8) bool {
    // ELF64 little endian only — every Linux target this toolkit builds.
    if (bytes.len < 0x40 or !std.mem.eql(u8, bytes[0..4], "\x7fELF")) return false;
    if (bytes[4] != 2 or bytes[5] != 1) return false;
    const sh_offset: u64 = std.mem.readInt(u64, bytes[0x28..0x30], .little);
    const sh_entsize: u16 = std.mem.readInt(u16, bytes[0x3a..0x3c], .little);
    const sh_count: u16 = std.mem.readInt(u16, bytes[0x3c..0x3e], .little);
    if (sh_offset == 0 or sh_count == 0 or sh_entsize < 0x40) return false;

    var index: u16 = 0;
    while (index < sh_count) : (index += 1) {
        const header = elfSectionSlice(bytes, sh_offset + @as(u64, index) * sh_entsize, 0x40) orelse return false;
        const sh_type = std.mem.readInt(u32, header[0x04..0x08], .little);
        const link = std.mem.readInt(u32, header[0x28..0x2c], .little);
        const offset = std.mem.readInt(u64, header[0x18..0x20], .little);
        const size = std.mem.readInt(u64, header[0x20..0x28], .little);
        const entsize = std.mem.readInt(u64, header[0x38..0x40], .little);
        // SHT_DYNAMIC = 6, SHT_DYNSYM = 11.
        if (sh_type != 6 and sh_type != 11) continue;
        if (link >= sh_count) continue;
        const link_header = elfSectionSlice(bytes, sh_offset + @as(u64, link) * sh_entsize, 0x40) orelse return false;
        const strtab = elfSectionSlice(bytes, std.mem.readInt(u64, link_header[0x18..0x20], .little), std.mem.readInt(u64, link_header[0x20..0x28], .little)) orelse return false;
        const table = elfSectionSlice(bytes, offset, size) orelse return false;
        if (sh_type == 6) {
            var cursor: usize = 0;
            while (cursor + 16 <= table.len) : (cursor += 16) {
                const tag: i64 = @bitCast(std.mem.readInt(u64, table[cursor..][0..8], .little));
                if (tag != 1) continue; // DT_NEEDED
                const name = elfStringAt(strtab, std.mem.readInt(u64, table[cursor + 8 ..][0..8], .little)) orelse continue;
                if (std.mem.indexOf(u8, name, "webkitgtk") != null or std.mem.indexOf(u8, name, "javascriptcoregtk") != null) return true;
            }
        } else {
            const stride: usize = if (entsize >= 24) @intCast(entsize) else 24;
            var cursor: usize = 0;
            while (cursor + 24 <= table.len) : (cursor += stride) {
                const name_offset: u32 = std.mem.readInt(u32, table[cursor..][0..4], .little);
                if (name_offset == 0) continue;
                const name = elfStringAt(strtab, name_offset) orelse continue;
                if (std.mem.startsWith(u8, name, "webkit_") or std.mem.startsWith(u8, name, "jsc_")) return true;
            }
        }
    }
    return false;
}

fn elfSectionSlice(bytes: []const u8, offset: u64, size: u64) ?[]const u8 {
    if (offset > bytes.len) return null;
    const start: usize = @intCast(offset);
    if (size > bytes.len - start) return null;
    return bytes[start .. start + @as(usize, @intCast(size))];
}

fn elfStringAt(strtab: []const u8, offset: u64) ?[]const u8 {
    if (offset >= strtab.len) return null;
    const start: usize = @intCast(offset);
    const end = std.mem.indexOfScalarPos(u8, strtab, start, 0) orelse return null;
    return strtab[start..end];
}

/// Whether a PE executable targets arm64, read from the COFF machine
/// field. Anything unrecognized falls back to x64, the default Windows
/// build target.
pub fn peExecutableIsArm64(io: std.Io, path: []const u8) !bool {
    return (try peExecutableArch(io, path)) == .aarch64;
}

fn peExecutableArch(io: std.Io, path: []const u8) !?manifest_tool.PackageArch {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var read_buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buffer);
    var header: [4096]u8 = undefined;
    const len = try reader.interface.readSliceShort(&header);
    if (len < 0x40 or header[0] != 'M' or header[1] != 'Z') return null;
    const pe_offset: usize = std.mem.readInt(u32, header[0x3c..0x40], .little);
    if (pe_offset > len - 6) return null;
    if (!std.mem.eql(u8, header[pe_offset..][0..4], "PE\x00\x00")) return null;
    const machine = std.mem.readInt(u16, header[pe_offset + 4 ..][0..2], .little);
    return switch (machine) {
        0x8664 => .x86_64,
        0xaa64 => .aarch64,
        else => null,
    };
}

fn copyFileToDir(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, source_path: []const u8, dest_subpath: []const u8) !void {
    _ = allocator;
    try std.Io.Dir.copyFile(std.Io.Dir.cwd(), source_path, dir, dest_subpath, io, .{ .make_path = true, .replace = true });
}

fn macosArchitectures(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    const result = try std.process.run(allocator, io, .{ .argv = &.{ "/usr/bin/lipo", "-archs", path } });
    defer allocator.free(result.stderr);
    errdefer allocator.free(result.stdout);
    if (result.term != .exited or result.term.exited != 0 or std.mem.trim(u8, result.stdout, " \r\n\t").len == 0) {
        std.debug.print("error: lipo -archs {s}: {s}\n", .{ path, result.stderr });
        return error.InvalidMacosBinary;
    }
    return result.stdout;
}

fn checkArchitectures(path: []const u8, required: []const u8, available: []const u8) !void {
    var needed = std.mem.tokenizeAny(u8, required, " \r\n\t");
    while (needed.next()) |arch| {
        var slices = std.mem.tokenizeAny(u8, available, " \r\n\t");
        while (slices.next()) |slice| {
            if (std.mem.eql(u8, slice, arch)) break;
        } else {
            std.debug.print("error: external_bin '{s}' is missing app architecture {s}\n", .{ path, arch });
            return error.MissingMacosArchitecture;
        }
    }
}

fn packageFileTarget(io: std.Io, options: PackageOptions, platform: manifest_tool.DesktopTarget) !manifest_tool.PackageFileTarget {
    if (manifest_tool.packagePlatformError(options.metadata)) |message| {
        std.debug.print("error: {s}\n", .{message});
        return error.InvalidPackagePlatforms;
    }
    if (!manifest_tool.packageFilesNeedArch(options.metadata, platform)) return .{ .platform = platform };
    if (options.binary_path) |path| {
        const arch: ?manifest_tool.PackageArch = switch (platform) {
            .windows => peExecutableArch(io, path) catch null,
            .linux => if (linux_appimage.executableArchAtPath(io, path)) |arch| switch (arch) {
                .x86_64 => .x86_64,
                .aarch64 => .aarch64,
            } else |_| null,
            .macos => unreachable,
        };
        if (arch) |detected| return .{ .platform = platform, .arch = detected };
    }
    std.debug.print("error: architecture-specific package entries need --binary <path> to a {t} x86_64 or aarch64 app executable\n", .{platform});
    return error.UnknownPackageArchitecture;
}

fn copyPackageFiles(allocator: std.mem.Allocator, io: std.Io, package_dir: std.Io.Dir, options: PackageOptions, target: manifest_tool.PackageFileTarget) !void {
    const meta = options.metadata;
    if (meta.external_bin.len == 0 and meta.resources.len == 0) return;
    const macos = options.target == .macos;
    const project = try std.Io.Dir.cwd().openDir(io, options.project_dir, .{});
    defer project.close(io);
    try manifest_tool.checkPackageFiles(io, project, meta, target, .package);
    const bin_dir = try package_dir.openDir(io, if (macos) "Contents/MacOS" else "bin", .{ .follow_symlinks = false });
    defer bin_dir.close(io);
    var app_archs: ?[]u8 = null;
    defer if (app_archs) |archs| allocator.free(archs);
    for (meta.external_bin) |bin| {
        if (!target.matches(bin.platforms)) continue;
        if (macos) {
            if (app_archs == null) {
                if (options.binary_path) |path| app_archs = try macosArchitectures(allocator, io, path);
            }
            const source = try std.fs.path.join(allocator, &.{ options.project_dir, bin.path });
            defer allocator.free(source);
            const slices = try macosArchitectures(allocator, io, source);
            defer allocator.free(slices);
            try checkArchitectures(bin.path, app_archs orelse "", slices);
        }
        try copyNewFile(project, bin.path, bin_dir, bin.destination(), io);
        try makeExecutable(bin_dir, io, bin.destination());
    }
    const resources = try package_dir.openDir(io, if (macos) "Contents/Resources" else "resources", .{ .follow_symlinks = false });
    defer resources.close(io);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var paths: ResourcePaths = .{ .arena = arena.allocator(), .platform = target.platform };
    for (meta.resources) |resource| {
        if (!target.matches(resource.platforms)) continue;
        // runSigning writes its plan after the payload has been assembled.
        if (macos and std.ascii.eqlIgnoreCase(resource.target[0 .. std.mem.indexOfScalar(u8, resource.target, '/') orelse resource.target.len], "signing-plan.txt"))
            return error.PackageNameConflict;
        const parent = try openResourceParent(io, resources, std.fs.path.dirnamePosix(resource.target) orelse "", &paths);
        defer parent.close(io);
        const kind = (try project.statFile(io, resource.path, .{})).kind;
        const name = try paths.claim(resource.target, kind);
        if (kind == .directory) {
            const src = try project.realPathFileAlloc(io, resource.path, allocator);
            defer allocator.free(src);
            const dest_dir = try openResourceDirectory(io, parent, name);
            defer dest_dir.close(io);
            const dest = try dest_dir.realPathFileAlloc(io, ".", allocator);
            defer allocator.free(dest);
            const relative = try std.fs.path.relative(allocator, src, null, src, dest);
            defer allocator.free(relative);
            if (!std.fs.path.isAbsolute(relative) and !std.mem.eql(u8, relative, "..") and !std.mem.startsWith(u8, relative, ".." ++ std.fs.path.sep_str))
                return error.ResourceContainsDestination;
            const source = try project.openDir(io, resource.path, .{ .iterate = true });
            defer source.close(io);
            try copyResourceDirectory(io, source, dest_dir, resource.target, &paths);
        } else {
            try copyNewFile(project, resource.path, parent, name, io);
        }
    }
}

fn copyNewFile(source: std.Io.Dir, path: []const u8, destination: std.Io.Dir, name: []const u8, io: std.Io) !void {
    std.Io.Dir.copyFile(source, path, destination, name, io, .{ .replace = false }) catch |err| {
        std.debug.print("error: copying '{s}' to '{s}': {t}\n", .{ path, name, err });
        return err;
    };
}

/// Track actual output entries using the target's case rules even when staging on
/// another filesystem. Shared directories keep the spelling of their first entry.
const ResourcePaths = struct {
    arena: std.mem.Allocator,
    platform: manifest_tool.DesktopTarget,
    entries: std.StringHashMapUnmanaged(Entry) = .empty,

    const Entry = struct { name: []const u8, kind: std.Io.File.Kind };

    fn claim(self: *ResourcePaths, path: []const u8, kind: std.Io.File.Kind) ![]const u8 {
        const name = std.fs.path.basenamePosix(path);
        // On Linux exact-name conflicts are already caught by the exclusive copy.
        if (self.platform == .linux) return name;
        const key = try std.ascii.allocLowerString(self.arena, path);
        const slot = try self.entries.getOrPut(self.arena, key);
        if (slot.found_existing) {
            if (kind == .directory and slot.value_ptr.kind == .directory) return slot.value_ptr.name;
            std.debug.print("error: duplicate resource destination '{s}'\n", .{path});
            return error.PathAlreadyExists;
        }
        slot.value_ptr.* = .{ .name = name, .kind = kind };
        return name;
    }
};

fn openResourceDirectory(io: std.Io, parent: std.Io.Dir, name: []const u8) !std.Io.Dir {
    parent.createDir(io, name, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    return parent.openDir(io, name, .{ .follow_symlinks = false });
}

fn openResourceParent(io: std.Io, resources: std.Io.Dir, path: []const u8, paths: *ResourcePaths) !std.Io.Dir {
    var dir = try resources.openDir(io, ".", .{});
    errdefer dir.close(io);
    var components = std.fs.path.ComponentIterator(.posix, u8).init(path);
    while (components.next()) |component| {
        const next = try openResourceDirectory(io, dir, try paths.claim(component.path, .directory));
        dir.close(io);
        dir = next;
    }
    return dir;
}

fn copyResourceDirectory(io: std.Io, source: std.Io.Dir, target: std.Io.Dir, target_path: []const u8, paths: *ResourcePaths) !void {
    var entries = source.iterate();
    while (try entries.next(io)) |entry| {
        try manifest_tool.validatePackageComponent(entry.name, paths.platform == .windows);
        const path = if (paths.platform == .linux) entry.name else try std.mem.join(paths.arena, "/", &.{ target_path, entry.name });
        const name = try paths.claim(path, entry.kind);
        switch (entry.kind) {
            .file => try copyNewFile(source, entry.name, target, name, io),
            .directory => {
                const from = try source.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
                defer from.close(io);
                const to = try openResourceDirectory(io, target, name);
                defer to.close(io);
                try copyResourceDirectory(io, from, to, path, paths);
            },
            else => return error.UnsupportedResourceEntry,
        }
    }
}

fn makeExecutable(dir: std.Io.Dir, io: std.Io, subpath: []const u8) !void {
    if (!std.Io.File.Permissions.has_executable_bit) return;

    var file = try dir.openFile(io, subpath, .{});
    defer file.close(io);
    const current_mode = (try file.stat(io)).permissions.toMode();
    const execute_if_readable = (current_mode & 0o444) >> 2;
    try file.setPermissions(io, .fromMode(current_mode | execute_if_readable));
}

fn readPath(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var read_buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buffer);
    return reader.interface.allocRemaining(allocator, .limited(128 * 1024 * 1024));
}

fn writeReport(allocator: std.mem.Allocator, dir: std.Io.Dir, io: std.Io, subpath: []const u8, options: PackageOptions, executable_name: []const u8, asset_count: usize, windows_subsystem: ?WindowsSubsystem) !void {
    const capabilities = try capabilityLines(allocator, options.metadata.capabilities);
    defer allocator.free(capabilities);
    const frontend = try frontendLines(allocator, options.frontend);
    defer allocator.free(frontend);
    const subsystem = try subsystemLine(allocator, windows_subsystem);
    defer allocator.free(subsystem);
    const artifact = try zonStringAlloc(allocator, std.fs.path.basename(options.output_path));
    defer allocator.free(artifact);
    const target = try zonStringAlloc(allocator, @tagName(options.target));
    defer allocator.free(target);
    const version = try zonStringAlloc(allocator, options.metadata.version);
    defer allocator.free(version);
    const app_id = try zonStringAlloc(allocator, options.metadata.id);
    defer allocator.free(app_id);
    const executable = try zonStringAlloc(allocator, executable_name);
    defer allocator.free(executable);
    const optimize = try zonStringAlloc(allocator, options.optimize);
    defer allocator.free(optimize);
    const web_engine = try zonStringAlloc(allocator, @tagName(options.web_engine));
    defer allocator.free(web_engine);
    // The web-layer verdict the artifact was staged under, in the same
    // "engine (source)" shape the package diagnostic prints — e.g.
    // "none (inferred: nothing in app.zon declares web use)" or
    // "webview2 (declared: capabilities)".
    const layer = webLayerFor(options);
    const web_layer_value = try std.fmt.allocPrint(allocator, "{s} ({s})", .{ webLayerEngineName(layer, options.target, options.web_engine), layer.sourceText() });
    defer allocator.free(web_layer_value);
    const web_layer = try zonStringAlloc(allocator, web_layer_value);
    defer allocator.free(web_layer);
    const signing = try zonStringAlloc(allocator, @tagName(options.signing.mode));
    defer allocator.free(signing);
    const report = try std.fmt.allocPrint(allocator,
        \\.{{
        \\  .artifact = {s},
        \\  .target = {s},
        \\  .version = {s},
        \\  .app_id = {s},
        \\  .executable = {s},
        \\  .optimize = {s},
        \\  .web_engine = {s},
        \\  .web_layer = {s},
        \\  .signing = {s},
        \\{s}  .asset_count = {d},
        \\{s}
        \\  .capabilities = .{{
        \\{s}
        \\  }},
        \\}}
        \\
    , .{
        artifact,
        target,
        version,
        app_id,
        executable,
        optimize,
        web_engine,
        web_layer,
        signing,
        subsystem,
        asset_count,
        frontend,
        capabilities,
    });
    defer allocator.free(report);
    try writeFile(dir, io, subpath, report);
}

fn capabilityLines(allocator: std.mem.Allocator, capabilities: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (capabilities) |capability| {
        const escaped = try zonStringAlloc(allocator, capability);
        defer allocator.free(escaped);
        try out.appendSlice(allocator, "    ");
        try out.appendSlice(allocator, escaped);
        try out.appendSlice(allocator, ",\n");
    }
    return out.toOwnedSlice(allocator);
}

/// The report's subsystem-verdict line, present only when the posture
/// check actually ran (a Windows package with a binary to probe): the
/// durable twin of the transient warning[package.console-subsystem],
/// in the same string style the report's other verdicts use.
fn subsystemLine(allocator: std.mem.Allocator, windows_subsystem: ?WindowsSubsystem) ![]const u8 {
    const subsystem = windows_subsystem orelse return allocator.dupe(u8, "");
    return std.fmt.allocPrint(allocator,
        \\  .subsystem = "{s}",
        \\
    , .{@tagName(subsystem)});
}

fn frontendLines(allocator: std.mem.Allocator, frontend: ?manifest_tool.FrontendMetadata) ![]const u8 {
    if (frontend) |config| {
        const dist = try zonStringAlloc(allocator, config.dist);
        defer allocator.free(dist);
        const entry = try zonStringAlloc(allocator, config.entry);
        defer allocator.free(entry);
        return std.fmt.allocPrint(allocator,
            \\  .frontend = .{{ .dist = {s}, .entry = {s}, .spa_fallback = {} }},
            \\
        , .{ dist, entry, config.spa_fallback });
    }
    return allocator.dupe(u8, "");
}

fn copyMacosCefRuntime(allocator: std.mem.Allocator, io: std.Io, app_dir: std.Io.Dir, cef_dir: []const u8) !void {
    try app_dir.createDirPath(io, "Contents/Frameworks");
    try app_dir.createDirPath(io, "Contents/Resources/cef");

    const framework_src = try std.fs.path.join(allocator, &.{ cef_dir, "Release", "Chromium Embedded Framework.framework" });
    defer allocator.free(framework_src);
    try copyTree(allocator, io, framework_src, app_dir, cef_framework_path);

    const resources_src = try std.fs.path.join(allocator, &.{ cef_dir, "Resources" });
    defer allocator.free(resources_src);
    copyTree(allocator, io, resources_src, app_dir, "Contents/Resources/cef") catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

fn copyDesktopCefRuntime(allocator: std.mem.Allocator, io: std.Io, package_dir: std.Io.Dir, target: PackageTarget, cef_dir: []const u8) !void {
    switch (target) {
        .linux, .windows => {},
        else => return error.UnsupportedWebEngine,
    }
    try package_dir.createDirPath(io, "bin");
    try package_dir.createDirPath(io, "resources/cef");

    const release_src = try std.fs.path.join(allocator, &.{ cef_dir, "Release" });
    defer allocator.free(release_src);
    try copyTree(allocator, io, release_src, package_dir, "bin");

    const resources_src = try std.fs.path.join(allocator, &.{ cef_dir, "Resources" });
    defer allocator.free(resources_src);
    copyTree(allocator, io, resources_src, package_dir, "resources/cef") catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };

    const locales_src = try std.fs.path.join(allocator, &.{ cef_dir, "locales" });
    defer allocator.free(locales_src);
    copyTree(allocator, io, locales_src, package_dir, "bin/locales") catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

fn cefPlatformForTarget(target: PackageTarget) ?cef.Platform {
    const current = cef.Platform.current() catch null;
    return switch (target) {
        .macos => if (current) |platform| switch (platform) {
            .macosx64, .macosarm64 => platform,
            else => .macosarm64,
        } else .macosarm64,
        .linux => if (current) |platform| switch (platform) {
            .linux64, .linuxarm64 => platform,
            else => .linux64,
        } else .linux64,
        .windows => if (current) |platform| switch (platform) {
            .windows64, .windowsarm64 => platform,
            else => .windows64,
        } else .windows64,
        .ios, .android => null,
    };
}

fn copyTree(allocator: std.mem.Allocator, io: std.Io, source_path: []const u8, dest_dir: std.Io.Dir, dest_subpath: []const u8) !void {
    var source_dir = try std.Io.Dir.cwd().openDir(io, source_path, .{ .iterate = true });
    defer source_dir.close(io);
    try dest_dir.createDirPath(io, dest_subpath);

    var walker = try source_dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        const dest = try std.fs.path.join(allocator, &.{ dest_subpath, entry.path });
        defer allocator.free(dest);
        switch (entry.kind) {
            .directory => try dest_dir.createDirPath(io, dest),
            .file => try std.Io.Dir.copyFile(source_dir, entry.path, dest_dir, dest, io, .{ .make_path = true, .replace = true }),
            else => {},
        }
    }
}

const cef_framework_path = "Contents/Frameworks/Chromium Embedded Framework.framework";

const SigningPlan = struct {
    targets: []const codesign.CodesignArgs = &.{},
    external_bin_count: usize = 0,
};

/// The caller owns the plan and its strings through an arena. List only
/// SDK-owned nested code and declared binaries. Resources are sealed as data.
fn macosSigningPlan(arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, options: PackageOptions) !SigningPlan {
    if (options.signing.mode == .none) return .{};
    const distribution = options.signing.mode == .identity;
    const identity = if (distribution) options.signing.identity orelse return error.MissingSigningIdentity else "-";
    var plan: std.ArrayList(codesign.CodesignArgs) = .empty;
    var sign: codesign.CodesignArgs = .{
        .identity = identity,
        .app_path = options.output_path,
        .hardened_runtime = true,
        .secure_timestamp = distribution,
    };
    const macos: manifest_tool.PackageFileTarget = .{ .platform = .macos };
    for (options.metadata.external_bin) |bin| {
        if (!macos.matches(bin.platforms)) continue;
        var nested = sign;
        nested.app_path = try std.fs.path.join(arena, &.{ options.output_path, "Contents/MacOS", bin.destination() });
        nested.identifier = try std.fmt.allocPrint(arena, "{s}.{s}", .{ options.metadata.id, bin.destination() });
        if (bin.entitlements) |path| nested.entitlements = try std.fs.path.join(arena, &.{ options.project_dir, path });
        try plan.append(arena, nested);
    }
    const external_bin_count = plan.items.len;
    if (options.service_binary_path != null) {
        const service = try std.mem.concat(arena, u8, &.{ options.metadata.name, "_services" });
        sign.app_path = try std.fs.path.join(arena, &.{ options.output_path, "Contents/MacOS", service });
        try plan.append(arena, sign);
    }
    if (options.web_engine == .chromium) {
        const libs_path = cef_framework_path ++ "/Libraries";
        const libs = dir.openDir(io, libs_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (libs) |libraries| {
            defer libraries.close(io);
            var entries = libraries.iterate();
            while (try entries.next(io)) |entry| {
                if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".dylib")) continue;
                sign.app_path = try std.fs.path.join(arena, &.{ options.output_path, libs_path, entry.name });
                try plan.append(arena, sign);
            }
        }
        sign.app_path = try std.fs.path.join(arena, &.{ options.output_path, cef_framework_path });
        try plan.append(arena, sign);
    }
    if (options.metadata.updates.enabled()) {
        var helper = sign;
        helper.app_path = try std.fs.path.join(arena, &.{ options.output_path, update_helper_path });
        helper.identifier = try std.fmt.allocPrint(arena, "{s}.native-update", .{options.metadata.id});
        try plan.append(arena, helper);
    }
    sign.app_path = options.output_path;
    sign.hardened_runtime = distribution;
    sign.entitlements = if (distribution) options.signing.entitlements else null;
    try plan.append(arena, sign);
    return .{ .targets = plan.items, .external_bin_count = external_bin_count };
}

fn readSigningEntitlements(arena: std.mem.Allocator, io: std.Io, path: []const u8) !xml_plist.Dictionary {
    const result = std.process.run(arena, io, .{
        .argv = &.{ "/usr/bin/plutil", "-convert", "xml1", "-o", "-", "--", path },
        .stdout_limit = .limited(128 * 1024 * 1024),
    }) catch |err| {
        std.debug.print("error: could not convert entitlements '{s}' with plutil ({t})\n", .{ path, err });
        return err;
    };
    if (result.term != .exited or result.term.exited != 0) {
        std.debug.print("error: plutil could not convert entitlements '{s}': {s}{s}\n", .{ path, result.stderr, result.stdout });
        return error.InvalidPlist;
    }
    return parseXmlPlist(arena, path, result.stdout);
}

/// Merge capture and JIT defaults into the outer app's entitlements for
/// identity signing. The caller removes the temporary file beside the bundle.
fn stageAppEntitlements(arena: std.mem.Allocator, io: std.Io, options: PackageOptions) !?[]const u8 {
    if (options.signing.mode != .identity or options.signing.identity == null) return null;
    const privacy = macosPrivacy(options.metadata);
    // The main executable doubles as Chromium's renderer. V8 needs JIT
    // permission when identity signing enables the hardened runtime.
    const needs_jit = options.web_engine == .chromium;
    if (!privacy.web_camera and !privacy.web_microphone and !needs_jit) return null;
    const custom: xml_plist.Dictionary = if (options.signing.entitlements) |path| try readSigningEntitlements(arena, io, path) else .{};
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.print("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\"><dict>\n{s}", .{custom.entries});
    const camera_key = "com.apple.security.device.camera";
    const mic_key = "com.apple.security.device.audio-input";
    const jit_key = "com.apple.security.cs.allow-jit";
    if (privacy.web_camera and !custom.keys.contains(camera_key)) try out.writer.writeAll("<key>" ++ camera_key ++ "</key><true/>\n");
    if (privacy.web_microphone and !custom.keys.contains(mic_key)) try out.writer.writeAll("<key>" ++ mic_key ++ "</key><true/>\n");
    if (needs_jit and !custom.keys.contains(jit_key)) try out.writer.writeAll("<key>" ++ jit_key ++ "</key><true/>\n");
    try out.writer.writeAll("</dict></plist>\n");

    var nonce: u64 = undefined;
    io.random(std.mem.asBytes(&nonce));
    const basename = try std.fmt.allocPrint(arena, ".native-entitlements-{x}.plist", .{nonce});
    const path = try std.fs.path.join(arena, &.{ std.fs.path.dirname(options.output_path) orelse ".", basename });
    const cwd = std.Io.Dir.cwd();
    const file = try cwd.createFile(io, path, .{ .exclusive = true });
    defer file.close(io);
    errdefer cwd.deleteFile(io, path) catch {};
    try file.writeStreamingAll(io, out.written());
    return path;
}

/// Write the signing plan before codesign seals Contents/Resources.
fn runSigning(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, options: PackageOptions) !bool {
    const plan_path = "Contents/Resources/signing-plan.txt";
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var signing_options = options;
    const staged = try stageAppEntitlements(arena.allocator(), io, options);
    defer if (staged) |path| std.Io.Dir.cwd().deleteFile(io, path) catch {};
    if (staged) |path| signing_options.signing.entitlements = path;
    const plan = macosSigningPlan(arena.allocator(), io, dir, signing_options) catch |err| switch (err) {
        error.MissingSigningIdentity => {
            try writeFile(dir, io, plan_path, "signing=identity\nno identity provided; bundle is unsigned\n");
            std.debug.print("error: --signing identity requires --identity <Developer ID Application certificate>\n", .{});
            return error.SigningFailed;
        },
        else => return err,
    };
    if (plan.targets.len == 0) {
        try writeFile(dir, io, plan_path, "signing=none\nunsigned local package\n");
        return false;
    }
    const plan_text = if (options.signing.mode == .identity)
        try std.fmt.allocPrint(arena.allocator(), "signing=identity\nsigned with {s}\n", .{options.signing.identity.?})
    else
        "signing=adhoc\nad-hoc signed\n";
    try writeFile(dir, io, plan_path, plan_text);
    errdefer writeFile(dir, io, plan_path, "signing failed\n") catch {};

    if (!runArchiveCommand(io, &.{ "/usr/bin/xattr", "-cr", options.output_path }, null)) {
        std.debug.print("error: xattr -cr failed for {s}\n", .{options.output_path});
        return error.SigningFailed;
    }
    // macosSigningPlan places the external binaries first, in manifest order.
    for (plan.targets[0..plan.external_bin_count]) |target| {
        codesign.warnIfDroppingEntitlements(allocator, io, target);
    }
    for (plan.targets) |target| {
        const result = try codesign.runSign(allocator, io, target);
        defer allocator.free(result.message);
        if (!result.ok) {
            std.debug.print("error: signing {s}: {s}\n", .{ target.app_path, trimmedToolOutput(result.message) });
            return error.SigningFailed;
        }
    }
    // The signature just applied must actually hold — the same strict
    // deep check an Apple silicon launch effectively runs. A bundle that
    // signs but does not verify (a stale seal, unsigned nested code) is
    // a packaging failure, not a report footnote.
    const verified = try codesign.verify(allocator, io, options.output_path);
    defer allocator.free(verified.message);
    if (!verified.ok) {
        std.debug.print("error: {s} was signed but failed `codesign --verify --deep --strict`, so it would be rejected at launch - codesign said:\n{s}\n  fix what codesign reports above and rerun `native package`\n", .{ options.output_path, trimmedToolOutput(verified.message) });
        return error.SignatureVerificationFailed;
    }
    return true;
}

fn signDistributionArtifact(allocator: std.mem.Allocator, io: std.Io, path: []const u8, identity: []const u8) !void {
    const signed = try codesign.signIdentityArtifact(allocator, io, path, identity);
    defer allocator.free(signed.message);
    if (!signed.ok) {
        std.debug.print("error: code signing distribution artifact {s} with \"{s}\" failed:\n{s}\n", .{ path, identity, trimmedToolOutput(signed.message) });
        return error.SigningFailed;
    }
    const verified = try codesign.verifyArtifact(allocator, io, path);
    defer allocator.free(verified.message);
    if (!verified.ok) {
        std.debug.print("error: signed distribution artifact {s} failed strict codesign verification:\n{s}\n", .{ path, trimmedToolOutput(verified.message) });
        return error.SignatureVerificationFailed;
    }
}

fn runNotarization(allocator: std.mem.Allocator, io: std.Io, path: []const u8, profile: []const u8, app_bundle: bool) !void {
    const result = if (app_bundle)
        try codesign.notarizeApp(allocator, io, .{ .artifact_path = path, .keychain_profile = profile })
    else
        try codesign.notarizeArtifact(allocator, io, .{ .artifact_path = path, .keychain_profile = profile }, null);
    defer allocator.free(result.message);
    if (!result.ok) {
        std.debug.print("error: notarization failed for {s}:\n{s}\n", .{ path, trimmedToolOutput(result.message) });
        return error.NotarizationFailed;
    }
}

/// codesign's output, trimmed of trailing newlines so the teaching
/// message's fix line lands directly under it (the output itself stays
/// verbatim).
fn trimmedToolOutput(output: []const u8) []const u8 {
    return std.mem.trimEnd(u8, output, "\r\n");
}

fn hasRegistrationMetadata(metadata: manifest_tool.Metadata) bool {
    return metadata.file_associations.len > 0 or metadata.url_schemes.len > 0;
}

fn appendFmt(allocator: std.mem.Allocator, out: *std.ArrayList(u8), comptime format: []const u8, args: anytype) !void {
    const text = try std.fmt.allocPrint(allocator, format, args);
    defer allocator.free(text);
    try out.appendSlice(allocator, text);
}

pub fn trimExtensionDot(extension: []const u8) []const u8 {
    if (extension.len > 0 and extension[0] == '.') return extension[1..];
    return extension;
}

fn macosDocumentTypes(allocator: std.mem.Allocator, metadata: manifest_tool.Metadata) ![]const u8 {
    if (metadata.file_associations.len == 0) return allocator.dupe(u8, "");

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator,
        \\  <key>CFBundleDocumentTypes</key>
        \\  <array>
        \\
    );
    for (metadata.file_associations) |association| {
        const name = try xmlEscapeAlloc(allocator, association.name);
        defer allocator.free(name);
        try appendFmt(allocator, &out,
            \\    <dict>
            \\      <key>CFBundleTypeName</key>
            \\      <string>{s}</string>
            \\      <key>CFBundleTypeRole</key>
            \\      <string>{s}</string>
            \\
        , .{ name, macosAssociationRole(association.role) });
        if (association.icon) |icon_path| {
            const icon = try xmlEscapeAlloc(allocator, std.fs.path.basename(icon_path));
            defer allocator.free(icon);
            try appendFmt(allocator, &out,
                \\      <key>CFBundleTypeIconFile</key>
                \\      <string>{s}</string>
                \\
            , .{icon});
        }
        if (association.extensions.len > 0) {
            try out.appendSlice(allocator,
                \\      <key>CFBundleTypeExtensions</key>
                \\      <array>
                \\
            );
            for (association.extensions) |extension| {
                const escaped = try xmlEscapeAlloc(allocator, trimExtensionDot(extension));
                defer allocator.free(escaped);
                try appendFmt(allocator, &out,
                    \\        <string>{s}</string>
                    \\
                , .{escaped});
            }
            try out.appendSlice(allocator,
                \\      </array>
                \\
            );
        }
        if (association.mime_types.len > 0) {
            try out.appendSlice(allocator,
                \\      <key>CFBundleTypeMIMETypes</key>
                \\      <array>
                \\
            );
            for (association.mime_types) |mime_type| {
                const escaped = try xmlEscapeAlloc(allocator, mime_type);
                defer allocator.free(escaped);
                try appendFmt(allocator, &out,
                    \\        <string>{s}</string>
                    \\
                , .{escaped});
            }
            try out.appendSlice(allocator,
                \\      </array>
                \\
            );
        }
        try out.appendSlice(allocator,
            \\    </dict>
            \\
        );
    }
    try out.appendSlice(allocator,
        \\  </array>
        \\
    );
    return out.toOwnedSlice(allocator);
}

fn macosUrlTypes(allocator: std.mem.Allocator, metadata: manifest_tool.Metadata) ![]const u8 {
    if (metadata.url_schemes.len == 0) return allocator.dupe(u8, "");

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator,
        \\  <key>CFBundleURLTypes</key>
        \\  <array>
        \\
    );
    for (metadata.url_schemes) |url_scheme| {
        const name_value = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ metadata.id, url_scheme.scheme });
        defer allocator.free(name_value);
        const name = try xmlEscapeAlloc(allocator, name_value);
        defer allocator.free(name);
        const scheme = try xmlEscapeAlloc(allocator, url_scheme.scheme);
        defer allocator.free(scheme);
        try appendFmt(allocator, &out,
            \\    <dict>
            \\      <key>CFBundleTypeRole</key>
            \\      <string>{s}</string>
            \\      <key>CFBundleURLName</key>
            \\      <string>{s}</string>
            \\      <key>CFBundleURLSchemes</key>
            \\      <array>
            \\        <string>{s}</string>
            \\      </array>
            \\    </dict>
            \\
        , .{ macosAssociationRole(url_scheme.role), name, scheme });
    }
    try out.appendSlice(allocator,
        \\  </array>
        \\
    );
    return out.toOwnedSlice(allocator);
}

fn macosAssociationRole(role: []const u8) []const u8 {
    if (std.mem.eql(u8, role, "editor")) return "Editor";
    if (std.mem.eql(u8, role, "shell")) return "Shell";
    if (std.mem.eql(u8, role, "none")) return "None";
    return "Viewer";
}

fn linuxDesktopEntry(allocator: std.mem.Allocator, metadata: manifest_tool.Metadata) ![]const u8 {
    const display_name = try desktopEntryEscapeAlloc(allocator, metadata.displayName());
    defer allocator.free(display_name);
    const executable = try desktopExecArgumentAlloc(allocator, metadata.name);
    defer allocator.free(executable);
    const field_code: []const u8 = if (metadata.url_schemes.len > 0) " %U" else if (metadata.file_associations.len > 0) " %F" else "";
    const mime_line = try linuxDesktopMimeLine(allocator, metadata);
    defer allocator.free(mime_line);
    return std.fmt.allocPrint(allocator,
        \\[Desktop Entry]
        \\Type=Application
        \\Name={s}
        \\Exec={s}{s}
        \\Icon=app-icon
        \\Categories=Utility;
        \\Comment={s} desktop application
        \\{s}
        \\
    , .{ display_name, executable, field_code, display_name, mime_line });
}

fn linuxDesktopMimeLine(allocator: std.mem.Allocator, metadata: manifest_tool.Metadata) ![]const u8 {
    if (!hasRegistrationMetadata(metadata)) return allocator.dupe(u8, "");

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "MimeType=");
    for (metadata.file_associations) |association| {
        if (association.mime_types.len > 0) {
            for (association.mime_types) |mime_type| {
                try out.appendSlice(allocator, mime_type);
                try out.append(allocator, ';');
            }
        } else {
            const generated = try linuxGeneratedMimeType(allocator, metadata, association);
            defer allocator.free(generated);
            try out.appendSlice(allocator, generated);
            try out.append(allocator, ';');
        }
    }
    for (metadata.url_schemes) |url_scheme| {
        try appendFmt(allocator, &out, "x-scheme-handler/{s};", .{url_scheme.scheme});
    }
    try out.append(allocator, '\n');
    return out.toOwnedSlice(allocator);
}

fn linuxMimeInfo(allocator: std.mem.Allocator, metadata: manifest_tool.Metadata) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<mime-info xmlns="http://www.freedesktop.org/standards/shared-mime-info">
        \\
    );
    for (metadata.file_associations) |association| {
        if (association.mime_types.len > 0) {
            for (association.mime_types) |mime_type| {
                try appendLinuxMimeType(allocator, &out, association, mime_type);
            }
        } else {
            const generated = try linuxGeneratedMimeType(allocator, metadata, association);
            defer allocator.free(generated);
            try appendLinuxMimeType(allocator, &out, association, generated);
        }
    }
    try out.appendSlice(allocator,
        \\</mime-info>
        \\
    );
    return out.toOwnedSlice(allocator);
}

fn appendLinuxMimeType(allocator: std.mem.Allocator, out: *std.ArrayList(u8), association: manifest_tool.FileAssociationMetadata, mime_type: []const u8) !void {
    const escaped_type = try xmlEscapeAlloc(allocator, mime_type);
    defer allocator.free(escaped_type);
    const comment = try xmlEscapeAlloc(allocator, association.name);
    defer allocator.free(comment);
    try appendFmt(allocator, out,
        \\  <mime-type type="{s}">
        \\    <comment>{s}</comment>
        \\
    , .{ escaped_type, comment });
    for (association.extensions) |extension| {
        const pattern = try std.fmt.allocPrint(allocator, "*.{s}", .{trimExtensionDot(extension)});
        defer allocator.free(pattern);
        const escaped_pattern = try xmlEscapeAlloc(allocator, pattern);
        defer allocator.free(escaped_pattern);
        try appendFmt(allocator, out,
            \\    <glob pattern="{s}"/>
            \\
        , .{escaped_pattern});
    }
    try out.appendSlice(allocator,
        \\  </mime-type>
        \\
    );
}

fn linuxGeneratedMimeType(allocator: std.mem.Allocator, metadata: manifest_tool.Metadata, association: manifest_tool.FileAssociationMetadata) ![]const u8 {
    const app = try slugComponentAlloc(allocator, metadata.name);
    defer allocator.free(app);
    const name = try slugComponentAlloc(allocator, association.name);
    defer allocator.free(name);
    return std.fmt.allocPrint(allocator, "application/x-{s}-{s}", .{ app, name });
}

fn windowsRegistrationScript(allocator: std.mem.Allocator, metadata: manifest_tool.Metadata, executable_name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const executable_subpath = try std.fmt.allocPrint(allocator, "bin\\{s}", .{executable_name});
    defer allocator.free(executable_subpath);
    const executable_literal = try powerShellStringAlloc(allocator, executable_subpath);
    defer allocator.free(executable_literal);

    try appendFmt(allocator, &out,
        \\$ErrorActionPreference = "Stop"
        \\$AppRoot = Split-Path -Parent $PSScriptRoot
        \\$Exe = Join-Path $AppRoot {s}
        \\$OpenCommand = '"' + $Exe + '" "%1"'
        \\
        \\function Set-DefaultValue([string]$Key, [string]$Value) {{
        \\    & reg.exe add $Key /ve /d $Value /f | Out-Null
        \\}}
        \\
        \\function Set-NamedValue([string]$Key, [string]$Name, [string]$Value) {{
        \\    & reg.exe add $Key /v $Name /d $Value /f | Out-Null
        \\}}
        \\
    , .{executable_literal});

    for (metadata.file_associations) |association| {
        const prog_id = try windowsProgId(allocator, metadata, association);
        defer allocator.free(prog_id);
        const prog_key = try std.fmt.allocPrint(allocator, "HKCU\\Software\\Classes\\{s}", .{prog_id});
        defer allocator.free(prog_key);
        const prog_key_literal = try powerShellStringAlloc(allocator, prog_key);
        defer allocator.free(prog_key_literal);
        const prog_id_literal = try powerShellStringAlloc(allocator, prog_id);
        defer allocator.free(prog_id_literal);
        const name_literal = try powerShellStringAlloc(allocator, association.name);
        defer allocator.free(name_literal);

        for (association.extensions) |extension| {
            const extension_key = try std.fmt.allocPrint(allocator, "HKCU\\Software\\Classes\\.{s}", .{trimExtensionDot(extension)});
            defer allocator.free(extension_key);
            const extension_key_literal = try powerShellStringAlloc(allocator, extension_key);
            defer allocator.free(extension_key_literal);
            try appendFmt(allocator, &out, "Set-DefaultValue {s} {s}\n", .{ extension_key_literal, prog_id_literal });
        }

        try appendFmt(allocator, &out,
            \\Set-DefaultValue {s} {s}
            \\Set-NamedValue {s} 'FriendlyTypeName' {s}
            \\Set-DefaultValue '{s}\DefaultIcon' $Exe
            \\Set-DefaultValue '{s}\shell\open\command' $OpenCommand
            \\
        , .{ prog_key_literal, name_literal, prog_key_literal, name_literal, prog_key, prog_key });
    }

    for (metadata.url_schemes) |url_scheme| {
        const scheme_key = try std.fmt.allocPrint(allocator, "HKCU\\Software\\Classes\\{s}", .{url_scheme.scheme});
        defer allocator.free(scheme_key);
        const scheme_key_literal = try powerShellStringAlloc(allocator, scheme_key);
        defer allocator.free(scheme_key_literal);
        const description = try std.fmt.allocPrint(allocator, "URL:{s}", .{url_scheme.scheme});
        defer allocator.free(description);
        const description_literal = try powerShellStringAlloc(allocator, description);
        defer allocator.free(description_literal);
        try appendFmt(allocator, &out,
            \\Set-DefaultValue {s} {s}
            \\Set-NamedValue {s} 'URL Protocol' ''
            \\Set-DefaultValue '{s}\shell\open\command' $OpenCommand
            \\
        , .{ scheme_key_literal, description_literal, scheme_key_literal, scheme_key });
    }

    try out.appendSlice(allocator, "Write-Host \"Registered file associations and URL schemes for this user.\"\n");
    return out.toOwnedSlice(allocator);
}

pub fn windowsProgId(allocator: std.mem.Allocator, metadata: manifest_tool.Metadata, association: manifest_tool.FileAssociationMetadata) ![]const u8 {
    const app = try windowsIdentifierComponentAlloc(allocator, metadata.id);
    defer allocator.free(app);
    const name = try windowsIdentifierComponentAlloc(allocator, association.name);
    defer allocator.free(name);
    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ app, name });
}

fn windowsIdentifierComponentAlloc(allocator: std.mem.Allocator, value: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (value) |ch| {
        if (isAsciiAlphanumeric(ch) or ch == '.') {
            try out.append(allocator, ch);
        }
    }
    if (out.items.len == 0) try out.appendSlice(allocator, "App");
    return out.toOwnedSlice(allocator);
}

fn powerShellStringAlloc(allocator: std.mem.Allocator, value: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '\'');
    for (value) |ch| {
        switch (ch) {
            '\'' => try out.appendSlice(allocator, "''"),
            0...8, 11...12, 14...0x1f => return error.InvalidName,
            else => try out.append(allocator, ch),
        }
    }
    try out.append(allocator, '\'');
    return out.toOwnedSlice(allocator);
}

fn slugComponentAlloc(allocator: std.mem.Allocator, value: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var last_dash = false;
    for (value) |ch| {
        if (isAsciiAlphanumeric(ch)) {
            try out.append(allocator, toLowerAscii(ch));
            last_dash = false;
        } else if (!last_dash and out.items.len > 0) {
            try out.append(allocator, '-');
            last_dash = true;
        }
    }
    if (last_dash) out.items.len -= 1;
    if (out.items.len == 0) try out.appendSlice(allocator, "item");
    return out.toOwnedSlice(allocator);
}

fn isAsciiAlphanumeric(ch: u8) bool {
    return (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9');
}

fn toLowerAscii(ch: u8) u8 {
    if (ch >= 'A' and ch <= 'Z') return ch + ('a' - 'A');
    return ch;
}

fn createArchive(allocator: std.mem.Allocator, io: std.Io, options: PackageOptions, arch: ?ArchiveArch) !?[]const u8 {
    const archive_path = try archivePath(allocator, options, arch, .distribution);
    errdefer allocator.free(archive_path);
    switch (options.target) {
        .ios, .android => {
            allocator.free(archive_path);
            return null;
        },
        .macos, .windows, .linux => {},
    }
    const archive_command_path = try absolutePathAlloc(allocator, io, archive_path);
    defer allocator.free(archive_command_path);

    const ok = switch (options.target) {
        .macos => try createMacosDmg(allocator, io, options, archive_command_path),
        .windows => blk: {
            writeZipArchive(allocator, io, options.output_path, archive_command_path) catch |err| {
                std.debug.print("error: could not write the ZIP: {s}\n", .{@errorName(err)});
                break :blk false;
            };
            break :blk true;
        },
        .linux => runArchiveCommand(io, &.{ "tar", "czf", archive_command_path, "-C", options.output_path, "." }, null),
        .ios, .android => unreachable,
    };

    if (!ok) {
        std.debug.print("error: archive creation failed for {s}\n", .{archive_path});
        return error.ArchiveCreationFailed;
    }
    return archive_path;
}

/// The Windows distribution archive: the package directory as a ZIP, with
/// its empty directories. The SDK writes it itself, because Windows has no
/// `zip` command. An archive already at the path is replaced, never added to.
fn writeZipArchive(allocator: std.mem.Allocator, io: std.Io, source: []const u8, archive_path: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entries = try zip_writer.collectDirectory(arena, io, source);
    var zip: std.Io.Writer.Allocating = .init(arena);
    try zip_writer.write(arena, &zip.writer, entries);
    var atomic = try std.Io.Dir.cwd().createFileAtomic(io, archive_path, .{ .make_path = true, .replace = true });
    defer atomic.deinit(io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = atomic.file.writer(io, &buffer);
    try writer.interface.writeAll(zip.written());
    try writer.interface.flush();
    try atomic.replace(io);
}

fn createMacosDmg(allocator: std.mem.Allocator, io: std.Io, options: PackageOptions, archive_path: []const u8) !bool {
    const dmg = options.metadata.dmg;
    const volume_name = dmg.volume_name orelse options.metadata.displayName();
    var nonce_bytes: [8]u8 = undefined;
    std.Io.random(io, &nonce_bytes);
    const nonce = std.mem.readInt(u64, &nonce_bytes, .little);
    const work_path = try std.fmt.allocPrint(allocator, "{s}.native-work-{x}", .{ archive_path, nonce });
    defer allocator.free(work_path);
    const work_absolute = try absolutePathAlloc(allocator, io, work_path);
    defer allocator.free(work_absolute);
    const rw_image_path = try std.fs.path.join(allocator, &.{ work_absolute, "staging.dmg" });
    defer allocator.free(rw_image_path);
    const source_path = try std.fs.path.join(allocator, &.{ work_absolute, "source" });
    defer allocator.free(source_path);
    const mount_path = try std.fs.path.join(allocator, &.{ work_absolute, "mount" });
    defer allocator.free(mount_path);
    const app_path = try absolutePathAlloc(allocator, io, options.output_path);
    defer allocator.free(app_path);

    var cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, work_path);
    var work_dir = try cwd.openDir(io, work_path, .{});
    defer work_dir.close(io);
    try work_dir.createDirPath(io, "source");
    try work_dir.createDirPath(io, "mount");

    var attached = false;
    defer {
        if (attached) {
            if (runArchiveCommand(io, &.{ "hdiutil", "detach", "-quiet", mount_path }, null) or
                runArchiveCommand(io, &.{ "hdiutil", "detach", "-quiet", "-force", mount_path }, null))
            {
                attached = false;
            } else {
                std.debug.print("warning: could not detach temporary DMG at {s}; leaving {s} for manual cleanup\n", .{ mount_path, work_path });
            }
        }
        if (!attached) cwd.deleteTree(io, work_path) catch {};
    }

    const app_name = try dmgAppBundleNameAlloc(allocator, options.metadata);
    defer allocator.free(app_name);
    var source_dir = try cwd.openDir(io, source_path, .{});
    defer source_dir.close(io);
    try stageDmgItems(allocator, io, options, source_dir, source_path, app_path, app_name);

    const retina_background_source = try dmgRetinaBackgroundSourceAlloc(allocator, io, options.project_dir, dmg.background);
    defer if (retina_background_source) |path| allocator.free(path);
    const background_name = try dmgBackgroundNameAlloc(allocator, dmg.background, retina_background_source != null);
    defer allocator.free(background_name);
    try stageDmgBackground(allocator, io, options, source_dir, source_path, background_name, retina_background_source);

    if (!runArchiveCommand(io, &.{ "hdiutil", "create", "-quiet", "-volname", volume_name, "-srcfolder", source_path, "-ov", "-format", "UDRW", "-fs", "HFS+", rw_image_path }, null)) return false;
    if (!runArchiveCommand(io, &.{ "hdiutil", "attach", "-quiet", rw_image_path, "-mountpoint", mount_path, "-nobrowse", "-noverify", "-noautoopen" }, null)) return false;
    attached = true;

    {
        var root = try cwd.openDir(io, mount_path, .{});
        defer root.close(io);
        dmg_layout.write(allocator, io, root, dmg, app_name, background_name) catch |err| {
            std.debug.print("error: could not write the DMG window layout to .DS_Store: {s}\n", .{@errorName(err)});
            return err;
        };
        // On a fresh HFS+ mount fseventsd initializes asynchronously. If
        // cleanup wins that race, the daemon creates its log during detach.
        // Hosts with volume logging disabled never create the UUID.
        for (0..40) |_| {
            root.access(io, ".fseventsd/fseventsd-uuid", .{}) catch |err| switch (err) {
                error.FileNotFound => {
                    try std.Io.sleep(io, .fromMilliseconds(50), .awake);
                    continue;
                },
                else => break,
            };
            break;
        }
        for ([_][]const u8{ ".fseventsd", ".Trashes" }) |name| {
            root.deleteTree(io, name) catch |err| {
                std.debug.print("error: could not remove {s} from the DMG: {s}\n", .{ name, @errorName(err) });
                return err;
            };
        }
    }

    if (!runArchiveCommand(io, &.{ "hdiutil", "detach", "-quiet", mount_path }, null)) {
        if (!runArchiveCommand(io, &.{ "hdiutil", "detach", "-quiet", "-force", mount_path }, null)) return false;
    }
    attached = false;
    return runArchiveCommand(io, &.{ "hdiutil", "convert", "-quiet", rw_image_path, "-ov", "-format", "UDZO", "-imagekey", "zlib-level=9", "-o", archive_path }, null);
}

fn dmgAppBundleNameAlloc(allocator: std.mem.Allocator, metadata: manifest_tool.Metadata) ![]u8 {
    var buffer: [255]u8 = undefined;
    return allocator.dupe(u8, try manifest_tool.dmgAppBundleName(&buffer, metadata));
}

fn stageDmgItems(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: PackageOptions,
    source_dir: std.Io.Dir,
    source_path: []const u8,
    app_path: []const u8,
    app_name: []const u8,
) !void {
    const app_destination = try std.fs.path.join(allocator, &.{ source_path, app_name });
    defer allocator.free(app_destination);
    if (!runArchiveCommand(io, &.{ "ditto", app_path, app_destination }, null)) {
        std.debug.print("error: packaged app could not be staged in the DMG\n", .{});
        return error.DmgItemCopyFailed;
    }

    const dmg = options.metadata.dmg;
    if (dmg.items.len == 0) {
        if (dmg.applications_link) try source_dir.symLink(io, "/Applications", "Applications", .{ .is_directory = true });
        return;
    }

    for (dmg.items) |item| switch (item.kind) {
        .app => {},
        .applications => try source_dir.symLink(io, "/Applications", "Applications", .{ .is_directory = true }),
        .file => {
            const item_path = item.path orelse return error.InvalidDmgItem;
            const item_name = manifest_tool.dmgItemDestinationName(item) orelse return error.InvalidDmgItem;
            if (std.ascii.eqlIgnoreCase(item_name, app_name)) {
                std.debug.print("error: DMG item {s} conflicts with the packaged app name\n", .{item_name});
                return error.DuplicateDmgItem;
            }
            const item_source = try std.fs.path.join(allocator, &.{ options.project_dir, item_path });
            defer allocator.free(item_source);
            const item_destination = try std.fs.path.join(allocator, &.{ source_path, item_name });
            defer allocator.free(item_destination);
            if (!runArchiveCommand(io, &.{ "ditto", item_source, item_destination }, null)) {
                std.debug.print("error: DMG item {s} could not be copied from {s}\n", .{ item_name, item_source });
                return error.DmgItemCopyFailed;
            }
        },
        .link => {
            const target = item.path orelse return error.InvalidDmgItem;
            const item_name = manifest_tool.dmgItemDestinationName(item) orelse return error.InvalidDmgItem;
            if (std.ascii.eqlIgnoreCase(item_name, app_name)) {
                std.debug.print("error: DMG item {s} conflicts with the packaged app name\n", .{item_name});
                return error.DuplicateDmgItem;
            }
            try source_dir.symLink(io, target, item_name, .{ .is_directory = true });
        },
    };
}

fn dmgRetinaBackgroundSourceAlloc(allocator: std.mem.Allocator, io: std.Io, project_dir: []const u8, background: ?[]const u8) !?[]const u8 {
    const path = background orelse return null;
    const retina_relative = (try manifest_tool.dmgRetinaRelativePathAlloc(allocator, path)) orelse return null;
    defer allocator.free(retina_relative);
    const retina_source = try std.fs.path.join(allocator, &.{ project_dir, retina_relative });
    errdefer allocator.free(retina_source);
    var file = std.Io.Dir.cwd().openFile(io, retina_source, .{}) catch {
        allocator.free(retina_source);
        return null;
    };
    file.close(io);
    return retina_source;
}

fn stageDmgBackground(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: PackageOptions,
    source_dir: std.Io.Dir,
    source_path: []const u8,
    background_name: []const u8,
    retina_background_source: ?[]const u8,
) !void {
    const dmg = options.metadata.dmg;
    try source_dir.createDirPath(io, ".background");
    const output_path = try std.fs.path.join(allocator, &.{ source_path, ".background", background_name });
    defer allocator.free(output_path);

    if (dmg.background) |background| {
        const background_source = try std.fs.path.join(allocator, &.{ options.project_dir, background });
        defer allocator.free(background_source);
        if (retina_background_source) |retina_source| {
            const extension = std.fs.path.extension(background);
            const one_x_name = try std.fmt.allocPrint(allocator, "background{s}", .{extension});
            defer allocator.free(one_x_name);
            const two_x_name = try std.fmt.allocPrint(allocator, "background@2x{s}", .{extension});
            defer allocator.free(two_x_name);
            const one_x_subpath = try std.fs.path.join(allocator, &.{ ".background", one_x_name });
            defer allocator.free(one_x_subpath);
            const two_x_subpath = try std.fs.path.join(allocator, &.{ ".background", two_x_name });
            defer allocator.free(two_x_subpath);
            try std.Io.Dir.copyFile(std.Io.Dir.cwd(), background_source, source_dir, one_x_subpath, io, .{ .make_path = true, .replace = true });
            try std.Io.Dir.copyFile(std.Io.Dir.cwd(), retina_source, source_dir, two_x_subpath, io, .{ .make_path = true, .replace = true });
            const one_x_path = try std.fs.path.join(allocator, &.{ source_path, one_x_subpath });
            defer allocator.free(one_x_path);
            const two_x_path = try std.fs.path.join(allocator, &.{ source_path, two_x_subpath });
            defer allocator.free(two_x_path);
            try assembleRetinaDmgBackground(io, one_x_path, two_x_path, output_path, "custom");
            try source_dir.deleteFile(io, one_x_subpath);
            try source_dir.deleteFile(io, two_x_subpath);
        } else {
            const output_subpath = try std.fs.path.join(allocator, &.{ ".background", background_name });
            defer allocator.free(output_subpath);
            try std.Io.Dir.copyFile(std.Io.Dir.cwd(), background_source, source_dir, output_subpath, io, .{ .make_path = true, .replace = true });
        }
        return;
    }

    const generated_1x = try defaultDmgBackgroundAtScale(allocator, dmg, 1);
    defer allocator.free(generated_1x);
    const generated_2x = try defaultDmgBackgroundAtScale(allocator, dmg, 2);
    defer allocator.free(generated_2x);
    try source_dir.writeFile(io, .{ .sub_path = ".background/background.png", .data = generated_1x });
    try source_dir.writeFile(io, .{ .sub_path = ".background/background@2x.png", .data = generated_2x });
    const one_x_path = try std.fs.path.join(allocator, &.{ source_path, ".background", "background.png" });
    defer allocator.free(one_x_path);
    const two_x_path = try std.fs.path.join(allocator, &.{ source_path, ".background", "background@2x.png" });
    defer allocator.free(two_x_path);
    try assembleRetinaDmgBackground(io, one_x_path, two_x_path, output_path, "generated");
    try source_dir.deleteFile(io, ".background/background.png");
    try source_dir.deleteFile(io, ".background/background@2x.png");
}

fn assembleRetinaDmgBackground(io: std.Io, one_x_path: []const u8, two_x_path: []const u8, output_path: []const u8, kind: []const u8) !void {
    if (!runArchiveCommandQuiet(io, &.{ "tiffutil", "-cathidpicheck", one_x_path, two_x_path, "-out", output_path }, null)) {
        std.debug.print("error: could not assemble the {s} 1x/2x DMG background with tiffutil; the @2x image must be exactly twice the base image's dimensions\n", .{kind});
        return error.DmgBackgroundAssemblyFailed;
    }
}

fn dmgBackgroundNameAlloc(allocator: std.mem.Allocator, background: ?[]const u8, has_retina_sibling: bool) ![]const u8 {
    const extension = if (background) |path| if (has_retina_sibling) ".tiff" else std.fs.path.extension(path) else ".tiff";
    return std.fmt.allocPrint(allocator, "background{s}", .{extension});
}

fn defaultDmgBackground(allocator: std.mem.Allocator, dmg: manifest_tool.DmgMetadata) ![]u8 {
    return defaultDmgBackgroundAtScale(allocator, dmg, 1);
}

fn defaultDmgBackgroundAtScale(allocator: std.mem.Allocator, dmg: manifest_tool.DmgMetadata, scale: usize) ![]u8 {
    std.debug.assert(scale > 0);
    const width: usize = @as(usize, dmg.window_width) * scale;
    const height: usize = @as(usize, dmg.window_height) * scale;
    const pixels = try allocator.alloc(u8, width * height * 4);
    defer allocator.free(pixels);

    for (0..height) |y| {
        const t = if (height > 1) @as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(height - 1)) else 0;
        const shade = [3]u8{
            @intFromFloat(@round(249.0 - 11.0 * t)),
            @intFromFloat(@round(250.0 - 11.0 * t)),
            @intFromFloat(@round(252.0 - 10.0 * t)),
        };
        for (0..width) |x| {
            const offset = (y * width + x) * 4;
            pixels[offset + 0] = shade[0];
            pixels[offset + 1] = shade[1];
            pixels[offset + 2] = shade[2];
            pixels[offset + 3] = 255;
        }
    }

    if (dmgInstallPositions(dmg) != null) drawDmgArrow(pixels, width, height, dmg, scale);
    return app_icon_tool.encodePng(allocator, pixels, width, height);
}

fn drawDmgArrow(pixels: []u8, width: usize, height: usize, dmg: manifest_tool.DmgMetadata, scale: usize) void {
    const install_positions = dmgInstallPositions(dmg) orelse return;
    const pixel_scale: f32 = @floatFromInt(scale);
    const app_x = @as(f32, @floatFromInt(install_positions.app.x)) * pixel_scale;
    const app_y = @as(f32, @floatFromInt(install_positions.app.y)) * pixel_scale;
    const applications_x = @as(f32, @floatFromInt(install_positions.applications.x)) * pixel_scale;
    const applications_y = @as(f32, @floatFromInt(install_positions.applications.y)) * pixel_scale;
    const dx = applications_x - app_x;
    const dy = applications_y - app_y;
    const distance = @sqrt(dx * dx + dy * dy);
    const app_margin = @as(f32, @floatFromInt(dmg.icon_size)) * pixel_scale * 0.64;
    // Finder's Applications folder glyph is optically wider than a typical
    // app glyph at the same icon-size setting. Give that end a little more
    // breathing room so the arrow reads centered between visible edges.
    const applications_margin = @as(f32, @floatFromInt(dmg.icon_size)) * pixel_scale * 0.71;
    if (distance <= app_margin + applications_margin + 28.0 * pixel_scale) return;
    const ux = dx / distance;
    const uy = dy / distance;
    const px = -uy;
    const py = ux;
    const start_x = app_x + ux * app_margin;
    const start_y = app_y + uy * app_margin;
    const end_x = applications_x - ux * applications_margin;
    const end_y = applications_y - uy * applications_margin;
    const head_length: f32 = @min(28.0 * pixel_scale, distance * 0.12);
    const head_width: f32 = head_length * 0.62;
    const head_x = end_x - ux * head_length;
    const head_y = end_y - uy * head_length;

    const segments = [3]DmgArrowSegment{
        .{ .ax = start_x, .ay = start_y, .bx = end_x, .by = end_y },
        .{ .ax = end_x, .ay = end_y, .bx = head_x + px * head_width, .by = head_y + py * head_width },
        .{ .ax = end_x, .ay = end_y, .bx = head_x - px * head_width, .by = head_y - py * head_width },
    };
    var shadow_segments = segments;
    for (&shadow_segments) |*segment| {
        segment.ay += 2 * pixel_scale;
        segment.by += 2 * pixel_scale;
    }

    const shadow = [3]u8{ 70, 74, 82 };
    drawDmgArrowShape(pixels, width, height, &shadow_segments, 8 * pixel_scale, shadow, 0.10);

    const arrow = [3]u8{ 105, 110, 120 };
    drawDmgArrowShape(pixels, width, height, &segments, 5 * pixel_scale, arrow, 0.58);
}

const DmgInstallPositions = struct {
    app: manifest_tool.DmgPosition,
    applications: manifest_tool.DmgPosition,
};

fn dmgInstallPositions(dmg: manifest_tool.DmgMetadata) ?DmgInstallPositions {
    if (dmg.items.len == 0) {
        if (!dmg.applications_link) return null;
        return .{ .app = dmg.app_position, .applications = dmg.applications_position };
    }
    var app: ?manifest_tool.DmgPosition = null;
    var applications: ?manifest_tool.DmgPosition = null;
    for (dmg.items) |item| switch (item.kind) {
        .app => app = item.position,
        .applications => applications = item.position,
        .file, .link => {},
    };
    return .{ .app = app orelse return null, .applications = applications orelse return null };
}

const DmgArrowSegment = struct {
    ax: f32,
    ay: f32,
    bx: f32,
    by: f32,
};

/// Rasterize the union of rounded line segments and blend it once. Taking the
/// maximum coverage prevents translucent joins from becoming darker, while
/// the one-pixel analytic fringe keeps diagonal and rounded edges smooth.
fn drawDmgArrowShape(pixels: []u8, width: usize, height: usize, segments: []const DmgArrowSegment, thickness: f32, color: [3]u8, alpha: f32) void {
    if (segments.len == 0 or thickness <= 0 or alpha <= 0) return;
    const radius = thickness * 0.5;
    for (0..height) |y| {
        for (0..width) |x| {
            const fx = @as(f32, @floatFromInt(x)) + 0.5;
            const fy = @as(f32, @floatFromInt(y)) + 0.5;
            var nearest_squared = std.math.inf(f32);
            for (segments) |segment| {
                const dx = segment.bx - segment.ax;
                const dy = segment.by - segment.ay;
                const length_squared = dx * dx + dy * dy;
                if (length_squared <= 0.001) continue;
                const projection = std.math.clamp(((fx - segment.ax) * dx + (fy - segment.ay) * dy) / length_squared, 0.0, 1.0);
                const distance_x = fx - (segment.ax + projection * dx);
                const distance_y = fy - (segment.ay + projection * dy);
                nearest_squared = @min(nearest_squared, distance_x * distance_x + distance_y * distance_y);
            }
            if (nearest_squared > (radius + 0.5) * (radius + 0.5)) continue;
            const coverage = std.math.clamp(radius + 0.5 - @sqrt(@max(nearest_squared, 0)), 0.0, 1.0);
            if (coverage <= 0) continue;
            const offset = (y * width + x) * 4;
            const pixel_alpha = alpha * coverage;
            const inverse = 1.0 - pixel_alpha;
            pixels[offset + 0] = @intFromFloat(@round(@as(f32, @floatFromInt(color[0])) * pixel_alpha + @as(f32, @floatFromInt(pixels[offset + 0])) * inverse));
            pixels[offset + 1] = @intFromFloat(@round(@as(f32, @floatFromInt(color[1])) * pixel_alpha + @as(f32, @floatFromInt(pixels[offset + 1])) * inverse));
            pixels[offset + 2] = @intFromFloat(@round(@as(f32, @floatFromInt(color[2])) * pixel_alpha + @as(f32, @floatFromInt(pixels[offset + 2])) * inverse));
        }
    }
}

fn absolutePathAlloc(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) return allocator.dupe(u8, path);
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    return std.fs.path.join(allocator, &.{ cwd, path });
}

fn runArchiveCommand(io: std.Io, argv: []const []const u8, cwd: ?[]const u8) bool {
    const child_cwd: std.process.Child.Cwd = if (cwd) |path| .{ .path = path } else .inherit;
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = child_cwd,
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch return false;
    const term = child.wait(io) catch return false;
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn runArchiveCommandQuiet(io: std.Io, argv: []const []const u8, cwd: ?[]const u8) bool {
    const child_cwd: std.process.Child.Cwd = if (cwd) |path| .{ .path = path } else .inherit;
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = child_cwd,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    const term = child.wait(io) catch return false;
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

const ArchiveArch = enum { x86_64, aarch64, universal };

fn archiveArchitecture(allocator: std.mem.Allocator, io: std.Io, options: PackageOptions) !?ArchiveArch {
    const binary = options.binary_path orelse return null;
    switch (options.target) {
        .windows => return if (try peExecutableIsArm64(io, binary)) .aarch64 else .x86_64,
        .linux => return switch (try linux_appimage.executableArchAtPath(io, binary)) {
            .aarch64 => .aarch64,
            .x86_64 => .x86_64,
        },
        .macos => {
            const architectures = try macosArchitectures(allocator, io, binary);
            defer allocator.free(architectures);
            var slices = std.mem.tokenizeAny(u8, architectures, " \r\n\t");
            var arm = false;
            var intel = false;
            while (slices.next()) |slice| {
                if (std.mem.eql(u8, slice, "arm64")) arm = true;
                if (std.mem.eql(u8, slice, "x86_64")) intel = true;
            }
            if (arm and intel) return .universal;
            if (arm) return .aarch64;
            if (intel) return .x86_64;
            return null;
        },
        .ios, .android => return null,
    }
}

const ArchiveKind = enum { distribution, update };

pub fn archivePath(allocator: std.mem.Allocator, options: PackageOptions, arch: ?ArchiveArch, kind: ArchiveKind) ![]const u8 {
    const suffix = if (kind == .update) "-update.zip" else archiveSuffix(options.target);
    const dir = std.fs.path.dirname(options.output_path) orelse ".";
    return std.fmt.allocPrint(allocator, "{s}/{s}-{s}-{s}{s}{s}-{s}{s}", .{
        dir,                           options.metadata.name,                     options.metadata.version, @tagName(options.target),
        if (arch != null) "-" else "", if (arch) |value| @tagName(value) else "", options.optimize,         suffix,
    });
}

fn archiveSuffix(target: PackageTarget) []const u8 {
    return switch (target) {
        .macos => ".dmg",
        .windows => ".zip",
        .linux => ".tar.gz",
        .ios, .android => "",
    };
}

test "desktop archive names include the packaged architecture when available" {
    const cases = [_]struct { PackageTarget, ?ArchiveArch, ArchiveKind, []const u8 }{
        .{ .macos, .aarch64, .distribution, "dist/demo-1.2.3-macos-aarch64-ReleaseFast.dmg" },
        .{ .macos, .x86_64, .distribution, "dist/demo-1.2.3-macos-x86_64-ReleaseFast.dmg" },
        .{ .macos, .universal, .distribution, "dist/demo-1.2.3-macos-universal-ReleaseFast.dmg" },
        .{ .macos, null, .distribution, "dist/demo-1.2.3-macos-ReleaseFast.dmg" },
        .{ .windows, .aarch64, .distribution, "dist/demo-1.2.3-windows-aarch64-ReleaseFast.zip" },
        .{ .windows, .x86_64, .distribution, "dist/demo-1.2.3-windows-x86_64-ReleaseFast.zip" },
        .{ .windows, null, .distribution, "dist/demo-1.2.3-windows-ReleaseFast.zip" },
        .{ .linux, .aarch64, .distribution, "dist/demo-1.2.3-linux-aarch64-ReleaseFast.tar.gz" },
        .{ .linux, .x86_64, .distribution, "dist/demo-1.2.3-linux-x86_64-ReleaseFast.tar.gz" },
        .{ .linux, null, .distribution, "dist/demo-1.2.3-linux-ReleaseFast.tar.gz" },
        .{ .macos, .aarch64, .update, "dist/demo-1.2.3-macos-aarch64-ReleaseFast-update.zip" },
        .{ .macos, .x86_64, .update, "dist/demo-1.2.3-macos-x86_64-ReleaseFast-update.zip" },
        .{ .macos, .universal, .update, "dist/demo-1.2.3-macos-universal-ReleaseFast-update.zip" },
        .{ .macos, null, .update, "dist/demo-1.2.3-macos-ReleaseFast-update.zip" },
    };
    for (cases) |case| {
        const target, const arch, const kind, const expected = case;
        const path = try archivePath(std.testing.allocator, .{
            .metadata = .{ .id = "dev.example.app", .name = "demo", .version = "1.2.3" },
            .output_path = "dist/demo",
            .optimize = "ReleaseFast",
            .target = target,
        }, arch, kind);
        defer std.testing.allocator.free(path);
        try std.testing.expectEqualStrings(expected, path);
    }
}

test "the Windows archive is the package directory as a ZIP, empty directories included" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-windows-archive";
    cwd.deleteTree(io, root) catch {};
    defer cwd.deleteTree(io, root) catch {};
    try cwd.createDirPath(io, root ++ "/demo/bin");
    try cwd.createDirPath(io, root ++ "/demo/resources/empty");
    try cwd.writeFile(io, .{ .sub_path = root ++ "/demo/bin/demo.exe", .data = "MZ" });
    try cwd.writeFile(io, .{ .sub_path = root ++ "/demo/stale.txt", .data = "old" });
    const options: PackageOptions = .{
        .target = .windows,
        .metadata = .{ .id = "dev.example.app", .name = "demo", .version = "1.2.3" },
        .output_path = root ++ "/demo",
        .optimize = "ReleaseFast",
    };
    // Packaging again replaces the archive instead of adding to it.
    allocator.free((try createArchive(allocator, io, options, .x86_64)).?);
    try cwd.deleteFile(io, root ++ "/demo/stale.txt");
    const archive_path = (try createArchive(allocator, io, options, .x86_64)).?;
    defer allocator.free(archive_path);
    try std.testing.expectEqualStrings(root ++ "/demo-1.2.3-windows-x86_64-ReleaseFast.zip", archive_path);

    try cwd.createDirPath(io, root ++ "/extracted");
    var extracted = try cwd.openDir(io, root ++ "/extracted", .{});
    defer extracted.close(io);
    var file = try cwd.openFile(io, archive_path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    try std.zip.extract(extracted, &reader, .{});
    const executable = try extracted.readFileAlloc(io, "bin/demo.exe", allocator, .unlimited);
    defer allocator.free(executable);
    try std.testing.expectEqualStrings("MZ", executable);
    var empty = try extracted.openDir(io, "resources/empty", .{});
    empty.close(io);
    try std.testing.expectError(error.FileNotFound, extracted.access(io, "stale.txt", .{}));
}

test "the Windows --archive ZIP holds the signed executables, and --no-sign leaves them as built" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-windows-archive-signed";
    try cwd.deleteTree(io, root);
    defer cwd.deleteTree(io, root) catch {};
    try cwd.createDirPath(io, root ++ "/assets");
    try cwd.createDirPath(io, root ++ "/vendor");
    const pe = testSubsystemPeBytes(2);
    try cwd.writeFile(io, .{ .sub_path = root ++ "/demo.exe", .data = &pe });
    try cwd.writeFile(io, .{ .sub_path = root ++ "/vendor/tool.exe", .data = "tool" });
    const windows = @import("builtin").os.tag == .windows;
    // Appends a marker, so a signed file differs from the built one.
    try cwd.writeFile(io, .{
        .sub_path = if (windows) root ++ "/sign.cmd" else root ++ "/sign.sh",
        .data = if (windows) "@echo signed>>\"%~1\"\r\n" else "printf signed >> \"$1\"\n",
    });
    var options: PackageOptions = .{
        .metadata = .{
            .id = "dev.example.demo",
            .name = "demo",
            .version = "1.0.0",
            .external_bin = &.{.{ .path = "vendor/tool.exe" }},
            .windows_sign_command = if (windows) "cmd.exe /d /c .\\sign.cmd %1" else "sh sign.sh %1",
        },
        .target = .windows,
        .output_path = root ++ "/signed/demo",
        .project_dir = root,
        .binary_path = root ++ "/demo.exe",
        .assets_dir = root ++ "/assets",
        .archive = true,
    };
    for ([_]bool{ false, true }) |no_sign| {
        options.no_sign = no_sign;
        if (no_sign) options.output_path = root ++ "/unsigned/demo";
        const stats = try createPackage(allocator, io, options);
        const archive_path = stats.archive_path.?;
        defer allocator.free(archive_path);
        const extracted_path = if (no_sign) root ++ "/unsigned/extracted" else root ++ "/signed/extracted";
        try cwd.createDirPath(io, extracted_path);
        var extracted = try cwd.openDir(io, extracted_path, .{});
        defer extracted.close(io);
        var file = try cwd.openFile(io, archive_path, .{});
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var reader = file.reader(io, &buffer);
        try std.zip.extract(extracted, &reader, .{});
        const app = try extracted.readFileAlloc(io, "bin/demo.exe", allocator, .unlimited);
        defer allocator.free(app);
        const tool = try extracted.readFileAlloc(io, "bin/tool.exe", allocator, .unlimited);
        defer allocator.free(tool);
        try std.testing.expectEqualSlices(u8, &pe, app[0..pe.len]);
        try std.testing.expectEqualStrings("tool", tool[0..4]);
        // The portable ZIP is not an install image.
        try std.testing.expectError(error.FileNotFound, extracted.access(io, "native-launcher.exe", .{}));
        try std.testing.expectError(error.FileNotFound, extracted.access(io, "native-install.json", .{}));
        if (no_sign) {
            try std.testing.expectEqual(pe.len, app.len);
            try std.testing.expectEqualStrings("tool", tool);
        } else {
            try std.testing.expectEqualStrings("signed", std.mem.trim(u8, app[pe.len..], " \r\n"));
            try std.testing.expectEqualStrings("signed", std.mem.trim(u8, tool[4..], " \r\n"));
        }
    }
}

test "a Windows package refuses an unparseable or doubled sign command before staging" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-windows-sign-command";
    try cwd.deleteTree(io, root);
    defer cwd.deleteTree(io, root) catch {};
    var options: PackageOptions = .{
        .metadata = .{ .id = "dev.example.demo", .name = "demo", .version = "1.0.0", .windows_sign_command = "signtool sign" },
        .target = .windows,
        .output_path = root ++ "/demo",
        .archive = true,
    };
    try std.testing.expectError(error.InvalidSignCommand, createPackage(allocator, io, options));
    options.metadata.windows_sign_command = "signtool sign %1";
    options.metadata.installer.sign_command = "signtool sign %1";
    try std.testing.expectError(error.DuplicateSignCommand, createPackage(allocator, io, options));
    try std.testing.expectError(error.FileNotFound, cwd.access(io, root ++ "/demo", .{}));
}

test "default DMG background follows the configured window and draws the install arrow" {
    const gpa = std.testing.allocator;
    const dmg: manifest_tool.DmgMetadata = .{
        .window_width = 420,
        .window_height = 280,
        .icon_size = 96,
        .app_position = .{ .x = 110, .y = 140 },
        .applications_position = .{ .x = 310, .y = 140 },
    };
    const encoded = try defaultDmgBackground(gpa, dmg);
    defer gpa.free(encoded);
    const header = app_icon_tool.pngHeader(encoded) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 420), header.width);
    try std.testing.expectEqual(@as(usize, 280), header.height);

    const retina = try defaultDmgBackgroundAtScale(gpa, dmg, 2);
    defer gpa.free(retina);
    const retina_header = app_icon_tool.pngHeader(retina) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 840), retina_header.width);
    try std.testing.expectEqual(@as(usize, 560), retina_header.height);

    const decoded = try app_icon_tool.decodePng(gpa, encoded);
    defer decoded.deinit(gpa);
    const arrow = (140 * decoded.width + 210) * 4;
    const clear = (140 * decoded.width + 24) * 4;
    try std.testing.expect(decoded.pixels[arrow] < decoded.pixels[clear]);
    try std.testing.expect(decoded.pixels[arrow + 1] < decoded.pixels[clear + 1]);
}

test "DMG arrow unions translucent joins and antialiases rounded edges" {
    var pixels: [20 * 20 * 4]u8 = @splat(255);
    const segments = [_]DmgArrowSegment{
        .{ .ax = 4, .ay = 10, .bx = 12, .by = 10 },
        .{ .ax = 12, .ay = 10, .bx = 9, .by = 7 },
        .{ .ax = 12, .ay = 10, .bx = 9, .by = 13 },
    };
    drawDmgArrowShape(&pixels, 20, 20, &segments, 5, .{ 0, 0, 0 }, 0.5);

    const joined = (9 * 20 + 11) * 4;
    try std.testing.expectEqual(@as(u8, 128), pixels[joined]);
    try std.testing.expectEqual(pixels[joined], pixels[joined + 1]);
    try std.testing.expectEqual(pixels[joined], pixels[joined + 2]);

    const antialiased_edge = (7 * 20 + 6) * 4;
    try std.testing.expect(pixels[antialiased_edge] > pixels[joined]);
    try std.testing.expect(pixels[antialiased_edge] < 255);
}

test "DMG background discovers an adjacent retina source" {
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-dmg-retina";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/art");
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/art/installer@2x.png", .data = "fixture" });

    const retina = (try dmgRetinaBackgroundSourceAlloc(std.testing.allocator, std.testing.io, root, "art/installer.png")).?;
    defer std.testing.allocator.free(retina);
    try std.testing.expectEqualStrings(root ++ "/art/installer@2x.png", retina);
    const background_name = try dmgBackgroundNameAlloc(std.testing.allocator, "art/installer.png", true);
    defer std.testing.allocator.free(background_name);
    try std.testing.expectEqualStrings("background.tiff", background_name);
}

test "assembled DMG background does not retain source images" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-dmg-background-cleanup";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/source");

    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.demo",
        .name = "demo",
        .version = "1.0.0",
        .dmg = .{
            .window_width = 320,
            .window_height = 240,
            .applications_link = false,
        },
    };
    var source_dir = try cwd.openDir(std.testing.io, root ++ "/source", .{});
    defer source_dir.close(std.testing.io);
    try stageDmgBackground(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .output_path = root ++ "/Demo.app",
    }, source_dir, root ++ "/source", "background.tiff", null);

    var background = try cwd.openFile(std.testing.io, root ++ "/source/.background/background.tiff", .{});
    background.close(std.testing.io);
    try std.testing.expectError(error.FileNotFound, cwd.openFile(std.testing.io, root ++ "/source/.background/background.png", .{}));
    try std.testing.expectError(error.FileNotFound, cwd.openFile(std.testing.io, root ++ "/source/.background/background@2x.png", .{}));
}

test "macOS archive rejects an invalid DMG background before staging the app" {
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-dmg-invalid-background";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/art");
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/art/installer.png", .data = "not a png" });

    try std.testing.expectError(error.InvalidDmgSource, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = .{
            .id = "dev.example.demo",
            .name = "demo",
            .display_name = "Demo",
            .version = "1.0.0",
            .dmg = .{ .background = "art/installer.png" },
        },
        .target = .macos,
        .output_path = root ++ "/Demo.app",
        .project_dir = root,
        .archive = true,
    }));
    try std.testing.expectError(error.FileNotFound, cwd.openDir(std.testing.io, root ++ "/Demo.app", .{}));
}

test "macOS archive rejects an app-name collision before staging the app" {
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-dmg-app-name-collision";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};

    const items = [_]manifest_tool.DmgItemMetadata{
        .{ .kind = .app, .position = .{ .x = 170, .y = 182 } },
        .{ .kind = .link, .path = "/Applications", .name = "Demo.app", .position = .{ .x = 490, .y = 182 } },
    };
    try std.testing.expectError(error.DuplicateDmgItem, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = .{
            .id = "dev.example.demo",
            .name = "demo",
            .display_name = "Demo",
            .version = "1.0.0",
            .dmg = .{ .items = &items },
        },
        .target = .macos,
        .output_path = root ++ "/Demo.app",
        .archive = true,
    }));
    try std.testing.expectError(error.FileNotFound, cwd.openDir(std.testing.io, root ++ "/Demo.app", .{}));
}

test "DMG app bundle uses the display name or explicit item override" {
    const default_name = try dmgAppBundleNameAlloc(std.testing.allocator, .{
        .id = "dev.example.demo",
        .name = "demo",
        .display_name = "Demo/Studio",
        .version = "1.0.0",
    });
    defer std.testing.allocator.free(default_name);
    try std.testing.expectEqualStrings("Demo-Studio.app", default_name);

    const items = [_]manifest_tool.DmgItemMetadata{
        .{ .kind = .app, .name = "Branded Installer.app", .position = .{ .x = 170, .y = 182 } },
    };
    const overridden = try dmgAppBundleNameAlloc(std.testing.allocator, .{
        .id = "dev.example.demo",
        .name = "demo",
        .display_name = "Demo Studio",
        .version = "1.0.0",
        .dmg = .{ .items = &items },
    });
    defer std.testing.allocator.free(overridden);
    try std.testing.expectEqualStrings("Branded Installer.app", overridden);
}

test "DMG explicit items stage the branded app, project contents, and links" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-dmg-items";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/Demo.app/Contents");
    try cwd.createDirPath(std.testing.io, root ++ "/project/Extras");
    try cwd.createDirPath(std.testing.io, root ++ "/source");
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/Demo.app/Contents/marker", .data = "app" });
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/project/README.pdf", .data = "readme" });
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/project/Extras/note.txt", .data = "bonus" });

    const items = [_]manifest_tool.DmgItemMetadata{
        .{ .kind = .app, .name = "Branded Demo", .position = .{ .x = 150, .y = 170 } },
        .{ .kind = .applications, .position = .{ .x = 510, .y = 170 } },
        .{ .kind = .file, .path = "README.pdf", .name = "Read Me.pdf", .position = .{ .x = 220, .y = 330 } },
        .{ .kind = .file, .path = "Extras", .name = "Bonus", .position = .{ .x = 330, .y = 330 } },
        .{ .kind = .link, .path = "/Applications", .name = "System Applications", .position = .{ .x = 440, .y = 330 } },
    };
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.demo",
        .name = "demo",
        .display_name = "Demo",
        .version = "1.0.0",
        .dmg = .{ .items = &items },
    };
    try manifest_tool.validateDmgSettings(metadata.dmg);
    const app_name = try dmgAppBundleNameAlloc(std.testing.allocator, metadata);
    defer std.testing.allocator.free(app_name);
    try std.testing.expectEqualStrings("Branded Demo.app", app_name);

    var source_dir = try cwd.openDir(std.testing.io, root ++ "/source", .{});
    defer source_dir.close(std.testing.io);
    try stageDmgItems(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .output_path = root ++ "/Demo.app",
        .project_dir = root ++ "/project",
    }, source_dir, root ++ "/source", root ++ "/Demo.app", app_name);

    var app_marker = try cwd.openFile(std.testing.io, root ++ "/source/Branded Demo.app/Contents/marker", .{});
    app_marker.close(std.testing.io);
    var readme = try cwd.openFile(std.testing.io, root ++ "/source/Read Me.pdf", .{});
    readme.close(std.testing.io);
    var bonus = try cwd.openFile(std.testing.io, root ++ "/source/Bonus/note.txt", .{});
    bonus.close(std.testing.io);
    var applications = try cwd.openDir(std.testing.io, root ++ "/source/Applications", .{});
    applications.close(std.testing.io);
    var system_applications = try cwd.openDir(std.testing.io, root ++ "/source/System Applications", .{});
    system_applications.close(std.testing.io);
}

test "archive command reports nonzero exit" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    try std.testing.expect(!runArchiveCommand(std.testing.io, &.{ "sh", "-c", "exit 7" }, null));
}

test "mobile package templates ship the toolkit hosts" {
    // The iOS host tier ships the toolkit-owned UIKit host over the
    // embed ABI (canvas presentation, input, IME, safe areas, CoreText
    // measurement, and the panic-path dyld shim the iOS SDK hides).
    const ios_host = ios_tool.host_source;
    try std.testing.expect(std.mem.indexOf(u8, ios_host, "native_sdk_app_viewport") != null);
    try std.testing.expect(std.mem.indexOf(u8, ios_host, "native_sdk_app_render_pixels") != null);
    try std.testing.expect(std.mem.indexOf(u8, ios_host, "native_sdk_app_scroll") != null);
    try std.testing.expect(std.mem.indexOf(u8, ios_host, "native_sdk_app_text_input_state") != null);
    try std.testing.expect(std.mem.indexOf(u8, ios_host, "native_sdk_app_set_text_measure") != null);
    try std.testing.expect(std.mem.indexOf(u8, ios_host, "native_sdk_app_set_asset_root") != null);
    try std.testing.expect(std.mem.indexOf(u8, ios_host, "native_sdk_app_set_data_root") != null);
    try std.testing.expect(std.mem.indexOf(u8, ios_host, "native_sdk_app_widget_semantics_by_id") != null);
    try std.testing.expect(std.mem.indexOf(u8, ios_host, "view.safeAreaInsets") != null);
    try std.testing.expect(std.mem.indexOf(u8, ios_host, "_dyld_get_image_header_containing_address") != null);

    // The Android host tier ships the same architecture over JNI: the
    // activity presents pixels, forwards touch/keyboard/IME, reports
    // safe-area and keyboard insets, and registers Paint measurement.
    const android_activity = android_tool.host_activity_source;
    try std.testing.expect(std.mem.indexOf(u8, android_activity, "System.loadLibrary(\"native_sdk_host\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, android_activity, "nativeTextInputState") != null);
    try std.testing.expect(std.mem.indexOf(u8, android_activity, "setComposingText") != null);
    try std.testing.expect(std.mem.indexOf(u8, android_activity, "finishComposingText") != null);
    try std.testing.expect(std.mem.indexOf(u8, android_activity, "InputMethodManager") != null);
    try std.testing.expect(std.mem.indexOf(u8, android_activity, "WindowInsets.Type.ime()") != null);
    try std.testing.expect(std.mem.indexOf(u8, android_activity, "WindowInsets.Type.displayCutout()") != null);
    try std.testing.expect(std.mem.indexOf(u8, android_activity, "nativeScrollableWidgetAt") != null);
    try std.testing.expect(std.mem.indexOf(u8, android_activity, "measureText") != null);
    try std.testing.expect(std.mem.indexOf(u8, android_activity, "native-sdk-automation") != null);
    const android_bridge = android_tool.host_bridge_source;
    try std.testing.expect(std.mem.indexOf(u8, android_bridge, "native_sdk_app_viewport") != null);
    try std.testing.expect(std.mem.indexOf(u8, android_bridge, "native_sdk_app_render_pixels") != null);
    try std.testing.expect(std.mem.indexOf(u8, android_bridge, "native_sdk_app_ime") != null);
    try std.testing.expect(std.mem.indexOf(u8, android_bridge, "native_sdk_app_text_input_state") != null);
    try std.testing.expect(std.mem.indexOf(u8, android_bridge, "native_sdk_app_set_text_measure") != null);
    try std.testing.expect(std.mem.indexOf(u8, android_bridge, "native_sdk_app_set_asset_root") != null);
    try std.testing.expect(std.mem.indexOf(u8, android_bridge, "native_sdk_app_set_data_root") != null);
    try std.testing.expect(std.mem.indexOf(u8, android_bridge, "ANativeWindow_fromSurface") != null);
    try std.testing.expect(std.mem.indexOf(u8, android_bridge, "WINDOW_FORMAT_RGBA_8888") != null);
}

test "mobile package artifacts use manifest identity metadata" {
    var cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(std.testing.io, ".zig-cache/test-package-mobile-identity");
    defer cwd.deleteTree(std.testing.io, ".zig-cache/test-package-mobile-identity") catch {};
    try cwd.createDirPath(std.testing.io, ".zig-cache/test-package-mobile-identity/assets");
    try cwd.writeFile(std.testing.io, .{ .sub_path = ".zig-cache/test-package-mobile-identity/assets/main.html", .data = "<h1>Mobile</h1>" });

    const shell_views = [_]manifest_tool.ShellViewMetadata{
        .{ .label = "mobile-header", .kind = "toolbar", .edge = "top", .height = 104 },
        .{ .label = "mobile-title", .kind = "label", .parent = "mobile-header", .text = "Field Console" },
        .{ .label = "mobile-status", .kind = "statusbar", .edge = "bottom", .height = 28, .text = "Shell ready" },
        .{ .label = "mobile-back", .kind = "button", .parent = "mobile-header", .text = "Go Back", .command = "mobile.go_back" },
        .{ .label = "mobile-refresh", .kind = "button", .parent = "mobile-header", .text = "Sync Now", .command = "mobile.sync" },
        .{ .label = "workspace", .kind = "webview", .url = "zero://app/index.html", .fill = true },
    };
    const shell_windows = [_]manifest_tool.ShellWindowMetadata{.{
        .label = "main",
        .title = "Field Console",
        .views = &shell_views,
    }};
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.native-sdk.mobile-app",
        .name = "mobile-demo",
        .display_name = "Mobile Demo",
        .version = "2.3.4",
        .frontend = .{ .dist = "dist", .entry = "main.html" },
        .shell = .{ .windows = &shell_windows },
    };

    const ios_stats = try createIosArtifact(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .output_path = ".zig-cache/test-package-mobile-identity/ios",
        .assets_dir = ".zig-cache/test-package-mobile-identity/assets",
        .frontend = metadata.frontend,
    });
    const android_stats = try createAndroidArtifact(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .output_path = ".zig-cache/test-package-mobile-identity/android",
        .assets_dir = ".zig-cache/test-package-mobile-identity/assets",
        .frontend = metadata.frontend,
    });
    try std.testing.expectEqual(@as(usize, 1), ios_stats.asset_count);
    try std.testing.expectEqual(@as(usize, 1), android_stats.asset_count);

    const plist = try readPath(std.testing.allocator, std.testing.io, ".zig-cache/test-package-mobile-identity/ios/Host/Info.plist");
    defer std.testing.allocator.free(plist);
    try std.testing.expect(std.mem.indexOf(u8, plist, "dev.native-sdk.mobile-app") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "Mobile Demo") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "2.3.4") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "UILaunchScreen") != null);

    // The generated Xcode project ties the host, library, and resources
    // together with the app.zon identity — archive-ready with zero edits.
    const pbxproj = try readPath(std.testing.allocator, std.testing.io, ".zig-cache/test-package-mobile-identity/ios/mobile-demo.xcodeproj/project.pbxproj");
    defer std.testing.allocator.free(pbxproj);
    try std.testing.expect(std.mem.indexOf(u8, pbxproj, "PRODUCT_BUNDLE_IDENTIFIER = \"dev.native-sdk.mobile-app\";") != null);
    try std.testing.expect(std.mem.indexOf(u8, pbxproj, "PRODUCT_NAME = \"mobile-demo\";") != null);
    try std.testing.expect(std.mem.indexOf(u8, pbxproj, "MARKETING_VERSION = \"2.3.4\";") != null);
    try std.testing.expect(std.mem.indexOf(u8, pbxproj, "INFOPLIST_FILE = \"Host/Info.plist\";") != null);
    const scheme = try readPath(std.testing.allocator, std.testing.io, ".zig-cache/test-package-mobile-identity/ios/mobile-demo.xcodeproj/xcshareddata/xcschemes/mobile-demo.xcscheme");
    defer std.testing.allocator.free(scheme);
    try std.testing.expect(std.mem.indexOf(u8, scheme, "BuildableName = \"mobile-demo.app\"") != null);
    const packaged_host = try readPath(std.testing.allocator, std.testing.io, ".zig-cache/test-package-mobile-identity/ios/Host/uikit_host.m");
    defer std.testing.allocator.free(packaged_host);
    try std.testing.expectEqualStrings(ios_tool.host_source, packaged_host);
    var ios_libraries = try cwd.openDir(std.testing.io, ".zig-cache/test-package-mobile-identity/ios/Libraries", .{});
    ios_libraries.close(std.testing.io);

    // The generated Android host project ties the manifest, host
    // sources, and resources together with the app.zon identity — the
    // debug APK assembles with zero edits when the toolchain is present
    // (skipped here: unit tests pass no environment to probe).
    const manifest = try readPath(std.testing.allocator, std.testing.io, ".zig-cache/test-package-mobile-identity/android/AndroidManifest.xml");
    defer std.testing.allocator.free(manifest);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "package=\"dev.native_sdk.mobile_app\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "android:versionName=\"2.3.4\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "android:label=\"Mobile Demo\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "android:name=\"dev.native_sdk.host.NativeSdkActivity\"") != null);
    const packaged_activity = try readPath(std.testing.allocator, std.testing.io, ".zig-cache/test-package-mobile-identity/android/Host/NativeSdkActivity.java");
    defer std.testing.allocator.free(packaged_activity);
    try std.testing.expectEqualStrings(android_tool.host_activity_source, packaged_activity);
    // Decode-to-fit must use ceiling-rounded power-of-two samples for
    // one-pixel panoramas, then enforce the axis cap only after the exact
    // resize. Checking the emitted host pins both the source asset and the
    // ordering that keeps an 8193x1 source loadable as 8192x1.
    try std.testing.expect(std.mem.indexOf(u8, packaged_activity, "int sampledHeight = (sourceHeight - 1) / nextSampleSize + 1;") != null);
    const exact_fit_index = std.mem.indexOf(u8, packaged_activity, "Bitmap fitted = Bitmap.createScaledBitmap") orelse return error.TestUnexpectedResult;
    const final_cap_index = std.mem.indexOf(u8, packaged_activity, "if (width > MAX_DECODED_IMAGE_DIMENSION || height > MAX_DECODED_IMAGE_DIMENSION || width > maxPixels / height)") orelse return error.TestUnexpectedResult;
    try std.testing.expect(exact_fit_index < final_cap_index);
    const packaged_bridge = try readPath(std.testing.allocator, std.testing.io, ".zig-cache/test-package-mobile-identity/android/Host/android_host.c");
    defer std.testing.allocator.free(packaged_bridge);
    try std.testing.expectEqualStrings(android_tool.host_bridge_source, packaged_bridge);
    const launcher_icon = try readPath(std.testing.allocator, std.testing.io, ".zig-cache/test-package-mobile-identity/android/res/mipmap-xxxhdpi/ic_launcher.png");
    defer std.testing.allocator.free(launcher_icon);
    try std.testing.expect(launcher_icon.len > 8);
    var android_libraries = try cwd.openDir(std.testing.io, ".zig-cache/test-package-mobile-identity/android/Libraries", .{});
    android_libraries.close(std.testing.io);

    const ios_asset = try readPath(std.testing.allocator, std.testing.io, ".zig-cache/test-package-mobile-identity/ios/Assets/dist/main.html");
    defer std.testing.allocator.free(ios_asset);
    try std.testing.expectEqualStrings("<h1>Mobile</h1>", ios_asset);

    const android_asset = try readPath(std.testing.allocator, std.testing.io, ".zig-cache/test-package-mobile-identity/android/assets/native-sdk/dist/main.html");
    defer std.testing.allocator.free(android_asset);
    try std.testing.expectEqualStrings("<h1>Mobile</h1>", android_asset);
}

test "mobile packages allow chromium desktop engine metadata" {
    var cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(std.testing.io, ".zig-cache/test-package-mobile-chromium");
    defer cwd.deleteTree(std.testing.io, ".zig-cache/test-package-mobile-chromium") catch {};
    try cwd.createDirPath(std.testing.io, ".zig-cache/test-package-mobile-chromium/assets");
    try cwd.writeFile(std.testing.io, .{ .sub_path = ".zig-cache/test-package-mobile-chromium/assets/index.html", .data = "<h1>Mobile</h1>" });

    const metadata: manifest_tool.Metadata = .{
        .id = "dev.native-sdk.mobile-chromium",
        .name = "mobile-chromium",
        .display_name = "Mobile Chromium",
        .version = "1.0.0",
        .frontend = .{ .dist = "dist", .entry = "index.html" },
    };

    const ios_stats = try createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .ios,
        .output_path = ".zig-cache/test-package-mobile-chromium/ios",
        .assets_dir = ".zig-cache/test-package-mobile-chromium/assets",
        .frontend = metadata.frontend,
        .web_engine = .chromium,
    });
    const android_stats = try createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .android,
        .output_path = ".zig-cache/test-package-mobile-chromium/android",
        .assets_dir = ".zig-cache/test-package-mobile-chromium/assets",
        .frontend = metadata.frontend,
        .web_engine = .chromium,
    });

    try std.testing.expectEqual(PackageTarget.ios, ios_stats.target);
    try std.testing.expectEqual(PackageTarget.android, android_stats.target);
    try std.testing.expectEqual(@as(usize, 1), ios_stats.asset_count);
    try std.testing.expectEqual(@as(usize, 1), android_stats.asset_count);
}

test "linux desktop entry contains app name" {
    const metadata: manifest_tool.Metadata = .{ .id = "dev.example.app", .name = "demo", .display_name = "Demo App", .version = "1.2.3" };
    const entry = try linuxDesktopEntry(std.testing.allocator, metadata);
    defer std.testing.allocator.free(entry);
    try std.testing.expect(std.mem.indexOf(u8, entry, "Name=Demo App") != null);
    try std.testing.expect(std.mem.indexOf(u8, entry, "Exec=\"demo\"") != null);
}

test "linux desktop metadata includes file associations and URL schemes" {
    const extensions = [_][]const u8{"md"};
    const associations = [_]manifest_tool.FileAssociationMetadata{.{
        .name = "Markdown Document",
        .extensions = &extensions,
    }};
    const schemes = [_]manifest_tool.UrlSchemeMetadata{.{ .scheme = "acme-notes" }};
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.app",
        .name = "demo",
        .display_name = "Demo App",
        .version = "1.2.3",
        .file_associations = &associations,
        .url_schemes = &schemes,
    };
    const entry = try linuxDesktopEntry(std.testing.allocator, metadata);
    defer std.testing.allocator.free(entry);
    try std.testing.expect(std.mem.indexOf(u8, entry, "Exec=\"demo\" %U") != null);
    try std.testing.expect(std.mem.indexOf(u8, entry, "MimeType=application/x-demo-markdown-document;x-scheme-handler/acme-notes;") != null);

    const mime_info = try linuxMimeInfo(std.testing.allocator, metadata);
    defer std.testing.allocator.free(mime_info);
    try std.testing.expect(std.mem.indexOf(u8, mime_info, "<mime-type type=\"application/x-demo-markdown-document\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, mime_info, "<glob pattern=\"*.md\"/>") != null);
}

test "linux desktop entry quotes executable names with spaces" {
    const extensions = [_][]const u8{"txt"};
    const associations = [_]manifest_tool.FileAssociationMetadata{.{
        .name = "Text Document",
        .extensions = &extensions,
    }};
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.spaced",
        .name = "Example App",
        .version = "1.2.3",
        .file_associations = &associations,
    };
    const entry = try linuxDesktopEntry(std.testing.allocator, metadata);
    defer std.testing.allocator.free(entry);
    try std.testing.expect(std.mem.indexOf(u8, entry, "Exec=\"Example App\" %F") != null);
}

test "artifact names include metadata target and optimize mode" {
    var buffer: [128]u8 = undefined;
    const metadata: manifest_tool.Metadata = .{ .id = "dev.example.app", .name = "demo", .version = "1.2.3" };
    try std.testing.expectEqualStrings("demo-1.2.3-macos-Debug.app", try artifactName(&buffer, metadata, .macos, "Debug"));
}

test "Composer plan keeps the first icon of each kind and declares both macOS icon resources" {
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.app",
        .name = "demo",
        .version = "1.0.0",
        .icons = &.{ "shared.svg", "art/R&D.icon", "second.icon", "old.icns", "second.icns", "win.ico", "second.png" },
    };
    const plan = resolveIconPlan(metadata);
    try std.testing.expectEqualStrings("art/R&D.icon", plan.composer.?);
    try std.testing.expectEqualStrings("old.icns", plan.prebuilt_icns.?);
    try std.testing.expectEqualStrings("shared.svg", plan.source_path.?);
    try std.testing.expectEqual(app_icon_tool.SourceKind.svg, plan.source_kind);
    try std.testing.expectEqualStrings("win.ico", plan.prebuilt_ico.?);

    const plist = try macosInfoPlist(std.testing.allocator, metadata, metadata.name, manifest_tool.macos_version.sdk_floor, .{});
    defer std.testing.allocator.free(plist);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try xml_plist.parse(arena.allocator(), plist);
    try std.testing.expectEqualStrings("AppIcon", parsed.getString("CFBundleIconName").?);
    try std.testing.expectEqualStrings("old.icns", parsed.getString("CFBundleIconFile").?);
}

test "Composer cleanup recognizes the root AppIcon string before and after XML1 normalization" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "Contents/Resources");
    const catalog = "Contents/Resources/Assets.car";
    for ([_][]const u8{
        "  <key>CFBundleIconName</key>\n  <string>AppIcon</string>\n",
        "\t<key>CFBundleIconName</key>\n\t<string>AppIcon</string>\n",
        "<key>CFBundleIconName</key><!-- icon --><string>App&#73;con</string>",
    }) |entry| {
        const plist = try std.fmt.allocPrint(std.testing.allocator, "<plist><dict>\n{s}</dict></plist>", .{entry});
        defer std.testing.allocator.free(plist);
        try tmp.dir.writeFile(io, .{ .sub_path = "Contents/Info.plist", .data = plist });
        try tmp.dir.writeFile(io, .{ .sub_path = catalog, .data = "generated" });
        try removePreviousComposerCatalog(std.testing.allocator, io, tmp.dir);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, catalog, .{}));
    }
}

test "Composer cleanup preserves a user catalog even when a nested icon matches" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "Contents/Resources");
    const catalog = "Contents/Resources/Assets.car";
    try tmp.dir.writeFile(io, .{ .sub_path = catalog, .data = "user" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Contents/Info.plist", .data =
        \\<plist><dict>
        \\<key>CFBundleIconName</key><string>UserBadge</string>
        \\<key>Nested</key><dict>
        \\  <key>CFBundleIconName</key>
        \\  <string>AppIcon</string>
        \\</dict></dict></plist>
    });
    try removePreviousComposerCatalog(std.testing.allocator, io, tmp.dir);
    try tmp.dir.access(io, catalog, .{});
}

test "Composer packaging requires macOS before trying actool" {
    if (@import("builtin").os.tag == .macos) return error.SkipZigTest;
    try std.testing.expectError(error.IconComposerRequiresMacos, bundleComposerResources(std.testing.allocator, std.testing.io, .cwd(), .{
        .metadata = .{ .id = "dev.example.app", .name = "demo", .version = "1.0.0", .icons = &.{"Beacon.icon"} },
        .output_path = "Demo.app",
    }, "Beacon.icon", null, "", manifest_tool.macos_version.sdk_floor));
}

test "plist template includes identity executable and version" {
    const metadata: manifest_tool.Metadata = .{ .id = "dev.example.app", .name = "demo", .display_name = "Demo App", .description = "A demo of the packaging pipeline.", .version = "1.2.3", .icons = &.{"assets/icon.icns"} };
    const plist = try macosInfoPlist(std.testing.allocator, metadata, "demo", manifest_tool.macos_version.sdk_floor, .{});
    defer std.testing.allocator.free(plist);
    try std.testing.expect(std.mem.indexOf(u8, plist, "CFBundleIdentifier") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "CFBundleDisplayName") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "dev.example.app") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "Demo App") != null);
    // CFBundleName is what the application menu shows: it must carry the
    // display name, never the lowercase manifest/executable name.
    try std.testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleName</key>\n  <string>Demo App</string>") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "<string>demo</string>\n  <key>CFBundleDisplayName</key>") == null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleExecutable</key>\n  <string>demo</string>") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "icon.icns") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "LSMinimumSystemVersion") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "11.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "CFBundleIconName") == null);
    // The manifest description reaches the About panel's footer key.
    try std.testing.expect(std.mem.indexOf(u8, plist, "NSHumanReadableCopyright") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "A demo of the packaging pipeline.") != null);

    // Without a description the key is absent, not emitted empty.
    const bare: manifest_tool.Metadata = .{ .id = "dev.example.app", .name = "demo", .version = "1.2.3" };
    const bare_plist = try macosInfoPlist(std.testing.allocator, bare, "demo", manifest_tool.macos_version.sdk_floor, .{});
    defer std.testing.allocator.free(bare_plist);
    try std.testing.expect(std.mem.indexOf(u8, bare_plist, "NSHumanReadableCopyright") == null);
}

test "plist capture usage descriptions follow manifest permissions" {
    const capture_permissions = [_][]const u8{ "microphone", "system_audio" };
    const capture: manifest_tool.Metadata = .{
        .id = "dev.example.recorder",
        .name = "recorder",
        .display_name = "Audio & Voice",
        .version = "1.0.0",
        .permissions = &capture_permissions,
    };
    const plist = try macosInfoPlist(std.testing.allocator, capture, "recorder", manifest_tool.macos_version.sdk_floor, .{});
    defer std.testing.allocator.free(plist);
    try std.testing.expect(std.mem.indexOf(u8, plist, "NSMicrophoneUsageDescription") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "NSAudioCaptureUsageDescription") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "NSScreenCaptureUsageDescription") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "Audio &amp; Voice captures microphone audio") != null);

    const bare: manifest_tool.Metadata = .{ .id = "dev.example.app", .name = "demo", .version = "1.0.0" };
    const bare_plist = try macosInfoPlist(std.testing.allocator, bare, "demo", manifest_tool.macos_version.sdk_floor, .{});
    defer std.testing.allocator.free(bare_plist);
    try std.testing.expect(std.mem.indexOf(u8, bare_plist, "demo uses the microphone when a page asks for it.") != null);
    try std.testing.expect(std.mem.indexOf(u8, bare_plist, "NSAudioCaptureUsageDescription") == null);
    try std.testing.expect(std.mem.indexOf(u8, bare_plist, "NSScreenCaptureUsageDescription") == null);
}

test "plist launch policy follows dock visibility" {
    const accessory: manifest_tool.Metadata = .{
        .id = "dev.example.menu",
        .name = "menu",
        .version = "1.0.0",
        .dock_visible = false,
    };
    const accessory_plist = try macosInfoPlist(std.testing.allocator, accessory, "menu", manifest_tool.macos_version.sdk_floor, .{});
    defer std.testing.allocator.free(accessory_plist);
    try std.testing.expect(std.mem.indexOf(u8, accessory_plist, "<key>LSUIElement</key>\n  <true/>") != null);

    const regular: manifest_tool.Metadata = .{ .id = "dev.example.app", .name = "demo", .version = "1.0.0" };
    const regular_plist = try macosInfoPlist(std.testing.allocator, regular, "demo", manifest_tool.macos_version.sdk_floor, .{});
    defer std.testing.allocator.free(regular_plist);
    try std.testing.expect(std.mem.indexOf(u8, regular_plist, "LSUIElement") == null);
}

test "package rejects accessory startup without a tray before staging an artifact" {
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-accessory-tray";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};

    try std.testing.expectError(error.MissingTrayCapability, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = .{
            .id = "dev.example.stranded",
            .name = "stranded",
            .version = "1.0.0",
            .dock_visible = false,
        },
        .target = .macos,
        .output_path = root ++ "/Stranded.app",
    }));
    try std.testing.expectError(error.FileNotFound, cwd.openDir(std.testing.io, root ++ "/Stranded.app", .{}));
}

test "plist template includes document and URL registrations" {
    const extensions = [_][]const u8{ "md", ".markdown" };
    const mime_types = [_][]const u8{"text/markdown"};
    const associations = [_]manifest_tool.FileAssociationMetadata{.{
        .name = "Markdown Document",
        .role = "editor",
        .extensions = &extensions,
        .mime_types = &mime_types,
        .icon = "assets/markdown.icns",
    }};
    const schemes = [_]manifest_tool.UrlSchemeMetadata{.{ .scheme = "acme-notes" }};
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.app",
        .name = "demo",
        .display_name = "Demo App",
        .version = "1.2.3",
        .file_associations = &associations,
        .url_schemes = &schemes,
    };
    const plist = try macosInfoPlist(std.testing.allocator, metadata, "demo", manifest_tool.macos_version.sdk_floor, .{});
    defer std.testing.allocator.free(plist);
    try std.testing.expect(std.mem.indexOf(u8, plist, "CFBundleDocumentTypes") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "CFBundleTypeRole") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "Editor") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "markdown.icns") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "<string>markdown</string>") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "text/markdown") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "CFBundleURLTypes") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "acme-notes") != null);
}

test "macOS package copies document type icons into resources" {
    var cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(std.testing.io, ".zig-cache/test-package-doc-icons");
    defer cwd.deleteTree(std.testing.io, ".zig-cache/test-package-doc-icons") catch {};
    try cwd.createDirPath(std.testing.io, ".zig-cache/test-package-doc-icons/assets");
    try cwd.createDirPath(std.testing.io, ".zig-cache/test-package-doc-icons/doc-icons");
    try cwd.writeFile(std.testing.io, .{ .sub_path = ".zig-cache/test-package-doc-icons/doc-icons/markdown.icns", .data = "icnsdoc-icon" });

    const extensions = [_][]const u8{"md"};
    const associations = [_]manifest_tool.FileAssociationMetadata{.{
        .name = "Markdown Document",
        .extensions = &extensions,
        .icon = ".zig-cache/test-package-doc-icons/doc-icons/markdown.icns",
    }};
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.app",
        .name = "demo",
        .version = "1.2.3",
        .file_associations = &associations,
    };

    _ = try createMacosApp(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .output_path = ".zig-cache/test-package-doc-icons/Demo.app",
        .assets_dir = ".zig-cache/test-package-doc-icons/assets",
    });

    const copied = try readPath(std.testing.allocator, std.testing.io, ".zig-cache/test-package-doc-icons/Demo.app/Contents/Resources/markdown.icns");
    defer std.testing.allocator.free(copied);
    try std.testing.expectEqualStrings("icnsdoc-icon", copied);
}

test "macOS package mirrors app assets at their app-relative path" {
    // The packaged host resolves relative asset paths against
    // Contents/Resources, so the bundle must carry the asset tree at the
    // same relative paths a dev run reads ("assets/music/track.mp3" →
    // Resources/assets/music/track.mp3) — never flattened into the
    // Resources root where no runtime path ever finds it.
    var cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(std.testing.io, ".zig-cache/test-package-asset-layout");
    defer cwd.deleteTree(std.testing.io, ".zig-cache/test-package-asset-layout") catch {};
    try cwd.createDirPath(std.testing.io, ".zig-cache/test-package-asset-layout/assets/music");
    try cwd.writeFile(std.testing.io, .{ .sub_path = ".zig-cache/test-package-asset-layout/assets/music/track.mp3", .data = "mp3-bytes" });

    const metadata: manifest_tool.Metadata = .{ .id = "dev.example.app", .name = "demo", .version = "1.2.3" };
    const stats = try createMacosApp(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .output_path = ".zig-cache/test-package-asset-layout/Demo.app",
        .assets_dir = ".zig-cache/test-package-asset-layout/assets",
    });
    try std.testing.expectEqual(@as(usize, 1), stats.asset_count);

    const bundled = try readPath(std.testing.allocator, std.testing.io, ".zig-cache/test-package-asset-layout/Demo.app/Contents/Resources/.zig-cache/test-package-asset-layout/assets/music/track.mp3");
    defer std.testing.allocator.free(bundled);
    try std.testing.expectEqualStrings("mp3-bytes", bundled);
}

test "windows and linux packages mirror app assets at their app-relative path" {
    // The packaged runner resolves "assets/music/track.mp3" against the
    // resources/ directory beside bin/, so the artifact keeps the asset
    // tree at the relative path a dev run reads.
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-desktop-asset-layout";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets/music");
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/assets/music/track.mp3", .data = "mp3-bytes" });

    const metadata: manifest_tool.Metadata = .{ .id = "dev.example.app", .name = "demo", .version = "1.2.3" };
    inline for (.{ PackageTarget.windows, PackageTarget.linux }) |target| {
        const output = root ++ "/demo-" ++ @tagName(target);
        const stats = try createPackage(std.testing.allocator, std.testing.io, .{
            .metadata = metadata,
            .target = target,
            .output_path = output,
            .assets_dir = root ++ "/assets",
        });
        try std.testing.expectEqual(@as(usize, 1), stats.asset_count);
        const packaged = try readPath(std.testing.allocator, std.testing.io, output ++ "/resources/" ++ root ++ "/assets/music/track.mp3");
        defer std.testing.allocator.free(packaged);
        try std.testing.expectEqualStrings("mp3-bytes", packaged);
        try std.testing.expectError(error.FileNotFound, readPath(std.testing.allocator, std.testing.io, output ++ "/resources/music/track.mp3"));
        if (target == .linux) {
            const entry = try readPath(std.testing.allocator, std.testing.io, output ++ "/share/applications/dev.example.app.desktop");
            defer std.testing.allocator.free(entry);
            try std.testing.expect(std.mem.indexOf(u8, entry, "Exec=\"demo\"") != null);
            try std.testing.expectError(error.FileNotFound, readPath(std.testing.allocator, std.testing.io, output ++ "/share/applications/demo.desktop"));
        }
    }
}

test "app-relative asset subpaths accept plain trees and reject escapes" {
    try std.testing.expectEqualStrings("assets", appRelativeAssetSubpath("assets").?);
    try std.testing.expectEqualStrings("data/sounds", appRelativeAssetSubpath("data/sounds").?);
    try std.testing.expect(appRelativeAssetSubpath("") == null);
    try std.testing.expect(appRelativeAssetSubpath(".") == null);
    try std.testing.expect(appRelativeAssetSubpath("./.") == null);
    try std.testing.expect(appRelativeAssetSubpath("../shared") == null);
    try std.testing.expect(appRelativeAssetSubpath("assets/../..") == null);
    try std.testing.expect(appRelativeAssetSubpath("/tmp/assets") == null);
}

test "windows registration script contains extension and protocol keys" {
    const extensions = [_][]const u8{"md"};
    const associations = [_]manifest_tool.FileAssociationMetadata{.{
        .name = "Markdown Document",
        .extensions = &extensions,
    }};
    const schemes = [_]manifest_tool.UrlSchemeMetadata{.{ .scheme = "acme-notes" }};
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.app",
        .name = "demo",
        .version = "1.2.3",
        .file_associations = &associations,
        .url_schemes = &schemes,
    };
    const script = try windowsRegistrationScript(std.testing.allocator, metadata, "demo.exe");
    defer std.testing.allocator.free(script);
    try std.testing.expect(std.mem.indexOf(u8, script, "bin\\demo.exe") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "HKCU\\Software\\Classes\\.md") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "dev.example.app.MarkdownDocument") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "HKCU\\Software\\Classes\\acme-notes") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "URL:acme-notes") != null);
}

test "copying files preserves executable permissions" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;

    var cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(std.testing.io, ".zig-cache/test-package-copy-mode");
    try cwd.createDirPath(std.testing.io, ".zig-cache/test-package-copy-mode/dest");
    defer cwd.deleteTree(std.testing.io, ".zig-cache/test-package-copy-mode") catch {};

    const source_path = ".zig-cache/test-package-copy-mode/source-bin";
    var source = try cwd.createFile(std.testing.io, source_path, .{ .permissions = .executable_file });
    try source.writeStreamingAll(std.testing.io, "test binary");
    source.close(std.testing.io);

    var dest_dir = try cwd.openDir(std.testing.io, ".zig-cache/test-package-copy-mode/dest", .{});
    defer dest_dir.close(std.testing.io);
    try copyFileToDir(std.testing.allocator, std.testing.io, dest_dir, source_path, "Contents/MacOS/app");

    var dest = try dest_dir.openFile(std.testing.io, "Contents/MacOS/app", .{});
    defer dest.close(std.testing.io);
    const dest_permissions = (try dest.stat(std.testing.io)).permissions;
    try std.testing.expect((dest_permissions.toMode() & 0o111) != 0);
}

test "macOS app executable is marked executable" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;

    var cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(std.testing.io, ".zig-cache/test-package-macos-mode");
    try cwd.createDirPath(std.testing.io, ".zig-cache/test-package-macos-mode/assets");
    defer cwd.deleteTree(std.testing.io, ".zig-cache/test-package-macos-mode") catch {};

    const source_path = ".zig-cache/test-package-macos-mode/source-bin";
    try cwd.writeFile(std.testing.io, .{ .sub_path = source_path, .data = "test binary" });

    const metadata: manifest_tool.Metadata = .{ .id = "dev.example.app", .name = "mode-test", .version = "1.2.3" };
    _ = try createMacosApp(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .output_path = ".zig-cache/test-package-macos-mode/ModeTest.app",
        .binary_path = source_path,
        .assets_dir = ".zig-cache/test-package-macos-mode/assets",
    });

    var app_dir = try cwd.openDir(std.testing.io, ".zig-cache/test-package-macos-mode/ModeTest.app", .{});
    defer app_dir.close(std.testing.io);
    var executable = try app_dir.openFile(std.testing.io, "Contents/MacOS/mode-test", .{});
    defer executable.close(std.testing.io);
    const permissions = (try executable.stat(std.testing.io)).permissions;
    try std.testing.expect((permissions.toMode() & 0o111) != 0);
}

test "desktop packages place the TypeScript service host beside the app" {
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-service-host";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets");
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/app", .data = "app" });
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/service", .data = "service" });

    const metadata: manifest_tool.Metadata = .{ .id = "dev.example.service", .name = "service-demo", .version = "1.0.0" };
    _ = try createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .linux,
        .output_path = root ++ "/linux",
        .binary_path = root ++ "/app",
        .service_binary_path = root ++ "/service",
        .assets_dir = root ++ "/assets",
    });
    var linux_dir = try cwd.openDir(std.testing.io, root ++ "/linux", .{});
    defer linux_dir.close(std.testing.io);
    var linux_service = try linux_dir.openFile(std.testing.io, "bin/service-demo_services", .{});
    linux_service.close(std.testing.io);

    _ = try createMacosApp(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .output_path = root ++ "/Service.app",
        .binary_path = root ++ "/app",
        .service_binary_path = root ++ "/service",
        .assets_dir = root ++ "/assets",
    });
    var mac_dir = try cwd.openDir(std.testing.io, root ++ "/Service.app", .{});
    defer mac_dir.close(std.testing.io);
    var mac_service = try mac_dir.openFile(std.testing.io, "Contents/MacOS/service-demo_services", .{});
    mac_service.close(std.testing.io);
}

test "normal build service host is discovered only for a service-bearing app" {
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-service-discovery";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/src/services/nested");
    try cwd.createDirPath(std.testing.io, root ++ "/zig-out/bin");
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/zig-out/bin/service-demo_services", .data = "service" });

    try std.testing.expect(!try projectHasTypeScriptServices(std.testing.allocator, std.testing.io, root));
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/src/services/types.d.ts", .data = "export interface Ignored {}" });
    try std.testing.expect(!try projectHasTypeScriptServices(std.testing.allocator, std.testing.io, root));
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/src/services/nested/feeds.ts", .data = "export function parse(): Uint8Array { return new Uint8Array(0); }" });
    try std.testing.expect(try projectHasTypeScriptServices(std.testing.allocator, std.testing.io, root));
    const discovered = (try discoverInstalledServiceBinary(std.testing.allocator, std.testing.io, root, "service-demo", .linux)).?;
    defer std.testing.allocator.free(discovered);
    try std.testing.expectEqualStrings(root ++ "/zig-out/bin/service-demo_services", discovered);

    try cwd.deleteTree(std.testing.io, root ++ "/src/services");
    try std.testing.expect(!try projectHasTypeScriptServices(std.testing.allocator, std.testing.io, root));
}

test "desktop chromium packages are rejected before CEF layout checks" {
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.demo",
        .name = "demo",
        .version = "0.1.0",
    };

    try std.testing.expectError(error.UnsupportedWebEngine, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .linux,
        .output_path = ".zig-cache/test-package-linux-chromium",
        .web_engine = .chromium,
        .cef_dir = ".zig-cache/missing-linux-cef",
    }));
    try std.testing.expectError(error.UnsupportedWebEngine, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .windows,
        .output_path = ".zig-cache/test-package-windows-chromium",
        .web_engine = .chromium,
        .cef_dir = ".zig-cache/missing-windows-cef",
    }));
}

test "package report records target signing and assets" {
    const metadata: manifest_tool.Metadata = .{ .id = "dev.example.app", .name = "demo", .version = "1.2.3" };
    var cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(std.testing.io, ".zig-cache/test-package-report");
    var dir = try cwd.openDir(std.testing.io, ".zig-cache/test-package-report", .{});
    defer dir.close(std.testing.io);
    try writeReport(std.testing.allocator, dir, std.testing.io, "package-manifest.zon", .{
        .metadata = metadata,
        .target = .linux,
        .output_path = ".zig-cache/test-package-report",
        .signing = .{ .mode = .none },
    }, "demo", 2, null);
    var buffer: [512]u8 = undefined;
    var file = try dir.openFile(std.testing.io, "package-manifest.zon", .{});
    defer file.close(std.testing.io);
    const len = try file.readPositionalAll(std.testing.io, &buffer, 0);
    try std.testing.expect(std.mem.indexOf(u8, buffer[0..len], ".target = \"linux\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, buffer[0..len], ".asset_count = 2") != null);
    // No subsystem check ran, so the report makes no subsystem claim.
    try std.testing.expect(std.mem.indexOf(u8, buffer[0..len], ".subsystem") == null);
}

test "adhoc packaging into a spaced output path signs and verifies" {
    // The reported release-breaker: `--output "<path with spaces>.app"`
    // packaged, exited 0, and shipped an UNSIGNED bundle because the
    // codesign command was a shell string the spaces split apart. The
    // pipeline now execs argv arrays, so the spaced path must sign — and
    // the strict deep verify (real codesign, darwin hosts only) is the
    // proof.
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package signed spaced";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets");

    const metadata: manifest_tool.Metadata = .{ .id = "dev.example.spaced-sign", .name = "spaced-demo", .version = "1.0.0" };
    const app_path = root ++ "/My Spaced Demo.app";
    const stats = try createMacosApp(gpa, std.testing.io, .{
        .metadata = metadata,
        .output_path = app_path,
        // A real Mach-O executable, so codesign has honest code to sign.
        .binary_path = "/bin/ls",
        .assets_dir = root ++ "/assets",
        .signing = .{ .mode = .adhoc },
    });
    try std.testing.expectEqual(SigningMode.adhoc, stats.signing_mode);
    try std.testing.expect(stats.signing_verified);

    // Pin the claim with an independent codesign run, not just the flag.
    const verified = try codesign.verify(gpa, std.testing.io, app_path);
    defer gpa.free(verified.message);
    try std.testing.expect(verified.ok);
}

test "a codesign failure fails packaging instead of shipping unsigned" {
    // An identity codesign cannot resolve exits nonzero; packaging must
    // surface that as an error (with codesign's reason printed), never
    // as a created artifact. Real codesign run: darwin hosts only.
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-signing-failure";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets");

    const metadata: manifest_tool.Metadata = .{ .id = "dev.example.sign-fail", .name = "sign-fail-demo", .version = "1.0.0" };
    try std.testing.expectError(error.SigningFailed, createMacosApp(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .output_path = root ++ "/Sign Fail Demo.app",
        .binary_path = "/bin/ls",
        .assets_dir = root ++ "/assets",
        .signing = .{ .mode = .identity, .identity = "native-sdk-no-such-identity" },
    }));
}

test "macOS --no-sign accepts unsigned mode and rejects signing and notarization" {
    const root = ".zig-cache/test-package-no-sign";
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    var options: PackageOptions = .{
        .target = .macos,
        .metadata = .{ .id = "dev.example.app", .name = "demo", .version = "1.2.3" },
        .output_path = root ++ "/Demo.app",
        .no_sign = true,
    };
    for ([_]SigningConfig{ .{ .mode = .adhoc }, .{ .mode = .identity }, .{ .identity = "Demo" } }) |signing| {
        options.signing = signing;
        try std.testing.expectError(error.ConflictingSigningOptions, createPackage(std.testing.allocator, std.testing.io, options));
    }
    options.signing = .{ .mode = .none };
    options.notarize = true;
    try std.testing.expectError(error.ConflictingSigningOptions, createPackage(std.testing.allocator, std.testing.io, options));
    options.notarize = false;
    const stats = try createPackage(std.testing.allocator, std.testing.io, options);
    try std.testing.expect(stats.signing_skipped);
    try std.testing.expect(!stats.signing_verified);
}

test "identity signing without an identity is a loud failure, not a silent unsigned bundle" {
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-signing-no-identity";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets");

    const metadata: manifest_tool.Metadata = .{ .id = "dev.example.no-identity", .name = "no-identity-demo", .version = "1.0.0" };
    try std.testing.expectError(error.SigningFailed, createMacosApp(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .output_path = root ++ "/NoIdentity.app",
        .assets_dir = root ++ "/assets",
        .signing = .{ .mode = .identity },
    }));
}

test "notarization refuses unsigned non-macos and uncredentialed packages before artifact creation" {
    const metadata: manifest_tool.Metadata = .{ .id = "dev.example.notarize", .name = "notarize-demo", .version = "1.0.0" };
    try std.testing.expectError(error.NotarizationRequiresIdentity, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .macos,
        .output_path = ".zig-cache/test-notarize-unsigned.app",
        .notarize = true,
    }));
    try std.testing.expectError(error.UnsupportedNotarizationTarget, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .linux,
        .output_path = ".zig-cache/test-notarize-linux",
        .signing = .{ .mode = .identity, .identity = "Developer ID Application: Test" },
        .notarize = true,
    }));
    try std.testing.expectError(error.MissingNotaryProfile, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .macos,
        .output_path = ".zig-cache/test-notarize-no-profile.app",
        .signing = .{ .mode = .identity, .identity = "Developer ID Application: Test" },
        .notarize = true,
    }));
}

test "an install scope is refused without the Windows installer, before artifact creation" {
    const metadata: manifest_tool.Metadata = .{ .id = "dev.example.scope", .name = "scope-demo", .version = "1.0.0" };
    try std.testing.expectError(error.InstallScopeRequiresInstaller, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .windows,
        .output_path = ".zig-cache/test-install-scope-no-installer",
        .install_scope = .machine,
    }));
    try std.testing.expectError(error.InstallScopeRequiresInstaller, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .linux,
        .output_path = ".zig-cache/test-install-scope-linux",
        .installer = true,
        .install_scope = .user,
    }));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, ".zig-cache/test-install-scope-no-installer", .{}));
}

test "AppImage flags are refused off a Linux target and host, before artifact creation" {
    const metadata: manifest_tool.Metadata = .{ .id = "dev.example.appimage", .name = "appimage-demo", .version = "1.0.0", .updates = .{ .feed_url = "https://example.com/{target}/native-update.json", .public_key = "11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=" } };
    const output = ".zig-cache/test-appimage-flags";
    try std.testing.expectError(error.AppImageRequiresLinuxTarget, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .windows,
        .output_path = output,
        .appimage = true,
    }));
    try std.testing.expectError(error.AppImageRuntimeRequiresAppImage, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .linux,
        .output_path = output,
        .appimage_runtime = "runtime-x86_64",
    }));
    // A Linux release is the AppImage, so there is no archive without one.
    try std.testing.expectError(error.UpdateArchiveRequiresAppImage, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .linux,
        .output_path = output,
        .update_archive = true,
    }));
    if (@import("builtin").os.tag != .linux) {
        try std.testing.expectError(error.UnsupportedAppImageHost, createPackage(std.testing.allocator, std.testing.io, .{
            .metadata = metadata,
            .target = .linux,
            .output_path = output,
            .appimage = true,
        }));
    }
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, output, .{}));
}

test "an AppImage carries the artifact's 256-pixel icon, or the default icon" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-appimage-icon";
    try cwd.deleteTree(io, root);
    defer cwd.deleteTree(io, root) catch {};
    try cwd.createDirPath(io, root);
    const fallback = try appImageIconAlloc(allocator, io, root);
    defer allocator.free(fallback);
    try std.testing.expect(std.mem.startsWith(u8, fallback, "\x89PNG\r\n\x1a\n"));
    // 256 pixels wide (the IHDR width).
    try std.testing.expectEqual(@as(u32, 256), std.mem.readInt(u32, fallback[16..20], .big));

    try cwd.createDirPath(io, root ++ "/share/icons/hicolor/256x256/apps");
    try cwd.writeFile(io, .{ .sub_path = root ++ "/share/icons/hicolor/256x256/apps/app-icon.png", .data = "the app's icon" });
    const icon = try appImageIconAlloc(allocator, io, root);
    defer allocator.free(icon);
    try std.testing.expectEqualStrings("the app's icon", icon);
}

test "a Linux package with --appimage --update-archive names the AppImage as the release" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!linux_appimage.mksquashfsAvailable(io)) return error.SkipZigTest;
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-appimage";
    try cwd.deleteTree(io, root);
    defer cwd.deleteTree(io, root) catch {};
    try cwd.createDirPath(io, root ++ "/assets");
    var elf = [_]u8{0} ** 64;
    @memcpy(elf[0..4], "\x7fELF");
    elf[4] = 2;
    elf[5] = 1;
    std.mem.writeInt(u16, elf[18..20], 183, .little);
    try cwd.writeFile(io, .{ .sub_path = root ++ "/appimage-demo", .data = &elf });
    // A stand-in for the pinned runtime, which would be downloaded.
    const runtime = "\x7fELF stand-in type-2 runtime";
    try cwd.writeFile(io, .{ .sub_path = root ++ "/runtime", .data = runtime });
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(runtime, &digest, .{});
    const sha256 = std.fmt.bytesToHex(digest, .lower);

    const metadata: manifest_tool.Metadata = .{ .id = "dev.example.appimage", .name = "appimage-demo", .version = "1.2.0", .updates = .{ .feed_url = "https://example.com/{target}/native-update.json", .public_key = "11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=" } };
    const stats = try createPackage(allocator, io, .{
        .metadata = metadata,
        .target = .linux,
        .output_path = root ++ "/appimage-demo-linux",
        .binary_path = root ++ "/appimage-demo",
        .assets_dir = root ++ "/assets",
        .appimage = true,
        .appimage_runtime = root ++ "/runtime",
        .appimage_runtime_pin = .{ .name = "runtime-aarch64", .bytes = runtime.len, .sha256 = &sha256 },
        .update_archive = true,
    });
    const appimage_path = stats.appimage_path.?;
    defer allocator.free(appimage_path);
    const archive_path = stats.update_archive_path.?;
    defer allocator.free(archive_path);
    // Named for the executable's architecture, beside the artifact.
    try std.testing.expectEqualStrings(root ++ "/appimage-demo-1.2.0-linux-aarch64.AppImage", appimage_path);
    try std.testing.expectEqualStrings(appimage_path, archive_path);
    const appimage = try cwd.readFileAlloc(io, appimage_path, allocator, .unlimited);
    defer allocator.free(appimage);
    try std.testing.expect(std.mem.startsWith(u8, appimage, runtime));
    try std.testing.expectEqualStrings("hsqs", appimage[runtime.len..][0..4]);
}

test "the Windows installer needs makensis and says how to install it, before artifact creation" {
    const metadata: manifest_tool.Metadata = .{ .id = "dev.example.scope", .name = "scope-demo", .version = "1.0.0" };
    const output = ".zig-cache/test-package-no-makensis";
    try std.testing.expectError(error.MakensisNotFound, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .windows,
        .output_path = output,
        .installer = true,
        .makensis_path = ".zig-cache/test-package-no-makensis-tool/makensis.exe",
    }));
    // --makensis belongs to the installer.
    try std.testing.expectError(error.MakensisRequiresInstaller, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .windows,
        .output_path = output,
        .makensis_path = "makensis",
    }));
    // So do the manifest's installer settings, refused before makensis.
    var bad = metadata;
    bad.installer.install_mode = "everyone";
    try std.testing.expectError(error.InvalidInstallerSettings, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = bad,
        .target = .windows,
        .output_path = output,
        .installer = true,
    }));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, output, .{}));
}

test "a Windows package refuses a malformed publisher, and only the installer warns about a missing one" {
    const metadata: manifest_tool.Metadata = .{ .id = "dev.example.publisher", .name = "publisher-demo", .version = "1.0.0" };
    const output = ".zig-cache/test-package-publisher";
    var bad = metadata;
    bad.publisher = "two\nlines";
    try std.testing.expectError(error.InvalidPublisher, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = bad,
        .target = .windows,
        .output_path = output,
    }));
    bad.publisher = "";
    try std.testing.expectError(error.InvalidPublisher, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = bad,
        .target = .windows,
        .output_path = output,
        .installer = true,
    }));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, output, .{}));

    try std.testing.expectEqualStrings(manifest_tool.missing_publisher_warning, missingPublisherWarning(.{ .metadata = metadata, .target = .windows, .output_path = output, .installer = true }).?);
    try std.testing.expect(missingPublisherWarning(.{ .metadata = metadata, .target = .windows, .output_path = output, .update_archive = true }) == null);
    try std.testing.expect(missingPublisherWarning(.{ .metadata = metadata, .target = .windows, .output_path = output }) == null);
    try std.testing.expect(missingPublisherWarning(.{ .metadata = metadata, .target = .linux, .output_path = output, .installer = true }) == null);
    var named = metadata;
    named.publisher = "Acme";
    try std.testing.expect(missingPublisherWarning(.{ .metadata = named, .target = .windows, .output_path = output, .installer = true }) == null);
}

test "the installer manifest lists the staged Windows files at their installed paths" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "dist");
    try tmp.dir.writeFile(io, .{ .sub_path = "dist/index.html", .data = "page" });
    try tmp.dir.writeFile(io, .{ .sub_path = "demo.exe", .data = &testSubsystemPeBytes(2) });
    try tmp.dir.writeFile(io, .{ .sub_path = "tool.exe", .data = "helper" });
    try tmp.dir.writeFile(io, .{ .sub_path = "data", .data = "resource" });
    const options: PackageOptions = .{
        .metadata = .{
            .id = "dev.example.demo",
            .name = "demo",
            .version = "1.0.0",
            .external_bin = &.{.{ .path = "tool.exe", .name = "search.exe" }},
            .resources = &.{.{ .path = "data", .target = "文档/示例 data.txt" }},
        },
        .target = .windows,
        .project_dir = root,
        .binary_path = try std.fs.path.join(arena, &.{ root, "demo.exe" }),
        .output_path = try std.fs.path.join(arena, &.{ root, "image" }),
        .assets_dir = try std.fs.path.join(arena, &.{ root, "dist" }),
        .frontend = .{ .dist = "dist", .entry = "index.html" },
    };
    _ = try createPackage(arena, io, options);
    const image = try prepareWindowsImage(arena, io, options, null);
    const script = try windows_installer.nsisScript(arena, io, image.options);
    var manifest: std.Io.Writer.Allocating = .init(arena);
    try windows_nsis.writeImageManifest(&manifest.writer, script.image);
    try std.testing.expectEqualStrings("README.txt\x00bin/demo.exe\x00bin/search.exe\x00native-install.json\x00" ++
        "native-launcher.exe\x00package-manifest.zon\x00resources/dist/asset-manifest.zon\x00resources/dist/index.html\x00resources/文档/示例 data.txt\x00", manifest.written());
}

test "a Windows package builds the installer and the update archive from one image (skipped without makensis)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var env = try std.testing.environ.createMap(allocator);
    defer env.deinit();
    const found = windows_nsis.find(allocator, io, .{ .env_map = &env }) catch return error.SkipZigTest;
    allocator.free(found);

    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-install-scope";
    try cwd.deleteTree(io, root);
    defer cwd.deleteTree(io, root) catch {};
    try cwd.createDirPath(io, root ++ "/assets");
    const pe = testSubsystemPeBytes(2);
    try cwd.writeFile(io, .{ .sub_path = root ++ "/scope-demo.exe", .data = &pe });

    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.scope",
        .name = "scope-demo",
        .version = "1.0.0",
        .updates = .{ .feed_url = "https://example.com/{target}/native-update.json", .public_key = "11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=" },
    };
    const stats = try createPackage(allocator, io, .{
        .metadata = metadata,
        .target = .windows,
        .output_path = root ++ "/scope-demo-windows",
        .binary_path = root ++ "/scope-demo.exe",
        .assets_dir = root ++ "/assets",
        .installer = true,
        .install_scope = .machine,
        .update_archive = true,
        .env_map = &env,
    });
    const installer_path = stats.installer_path.?;
    defer allocator.free(installer_path);
    const update_archive_path = stats.update_archive_path.?;
    defer allocator.free(update_archive_path);
    try std.testing.expectEqualStrings("scope-demo-1.0.0-windows-x86_64-setup.exe", std.fs.path.basename(installer_path));
    const installer = try cwd.readFileAlloc(io, installer_path, allocator, .unlimited);
    defer allocator.free(installer);
    try std.testing.expect(std.mem.startsWith(u8, installer, "MZ"));
    try cwd.access(io, update_archive_path, .{});
    // The script goes once makensis has built the installer.
    try std.testing.expectError(error.FileNotFound, cwd.access(io, root ++ "/scope-demo-1.0.0-windows-x86_64-setup.nsi", .{}));
    try std.testing.expectError(error.FileNotFound, cwd.access(io, root ++ "/scope-demo-1.0.0-windows-x86_64-setup.exe.files", .{}));
    try cwd.access(io, root ++ "/scope-demo-windows/native-launcher.exe", .{});
}

test "native-only windows package ships no WebView2 loader and reports web layer none" {
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-native-only-windows";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets");
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/app-binary", .data = "not a real exe" });

    // A canvas app shape: gpu capabilities, no frontend, no webview.
    const capabilities = [_][]const u8{ "native_views", "gpu_surfaces" };
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.canvas",
        .name = "canvas-demo",
        .version = "1.0.0",
        .capabilities = &capabilities,
    };

    const stats = try createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .windows,
        .output_path = root ++ "/demo-windows",
        .binary_path = root ++ "/app-binary",
        .assets_dir = root ++ "/assets",
    });
    try std.testing.expect(!stats.web_layer.?.enabled);

    // No loader staged next to the binary.
    var dir = try cwd.openDir(std.testing.io, root ++ "/demo-windows", .{});
    defer dir.close(std.testing.io);
    try std.testing.expectError(error.FileNotFound, dir.openFile(std.testing.io, "bin/WebView2Loader.dll", .{}));

    // No frontend dist directory (native-only packages bundle plain assets).
    try std.testing.expectError(error.FileNotFound, dir.openDir(std.testing.io, "resources/dist", .{}));

    // The report carries the verdict.
    const report = try readPath(std.testing.allocator, std.testing.io, root ++ "/demo-windows/package-manifest.zon");
    defer std.testing.allocator.free(report);
    try std.testing.expect(std.mem.indexOf(u8, report, ".web_layer = \"none (inferred: nothing in app.zon declares web use)\"") != null);
}

test "webview-declaring package reports the web layer as declared" {
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-web-layer-declared";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets");

    const capabilities = [_][]const u8{ "webview", "js_bridge" };
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.web",
        .name = "web-demo",
        .version = "1.0.0",
        .capabilities = &capabilities,
    };

    // No binary: the loader copy is not exercised (it needs a framework
    // root), but the report and stats still carry the declared verdict.
    const stats = try createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .windows,
        .output_path = root ++ "/demo-windows",
        .assets_dir = root ++ "/assets",
    });
    try std.testing.expect(stats.web_layer.?.enabled);
    try std.testing.expectEqual(manifest_tool.WebLayerReason.capability, stats.web_layer.?.reason);
    // No binary means the subsystem check never ran: no verdict to carry.
    try std.testing.expectEqual(@as(?WindowsSubsystem, null), stats.windows_subsystem);

    const report = try readPath(std.testing.allocator, std.testing.io, root ++ "/demo-windows/package-manifest.zon");
    defer std.testing.allocator.free(report);
    try std.testing.expect(std.mem.indexOf(u8, report, ".web_layer = \"webview2 (declared: capabilities)\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, ".subsystem") == null);
}

test "package refuses a manifest that excludes the web layer while declaring web content" {
    const capabilities = [_][]const u8{"webview"};
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.conflict",
        .name = "conflict-demo",
        .version = "1.0.0",
        .capabilities = &capabilities,
        .webview_layer = "exclude",
    };
    try std.testing.expectError(error.WebViewLayerConflict, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .windows,
        .output_path = ".zig-cache/test-package-web-layer-conflict",
    }));
}

test "package web layer follows the resolved engine, not the raw manifest" {
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-web-layer-resolved-engine";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets");
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/assets/index.html", .data = "<h1>Web</h1>" });

    // A system manifest with no web declarations, packaged with the
    // engine the CLI resolved from `--web-engine chromium`: the layer
    // ships, and the verdict names the engine as the cause.
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.resolved",
        .name = "resolved-demo",
        .version = "1.0.0",
    };
    const stats = try createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .ios,
        .output_path = root ++ "/ios",
        .assets_dir = root ++ "/assets",
        .web_engine = .chromium,
    });
    try std.testing.expect(stats.web_layer.?.enabled);
    try std.testing.expectEqual(manifest_tool.WebLayerReason.chromium_engine, stats.web_layer.?.reason);
}

test "package refuses an exclude against a resolved Chromium engine" {
    // `.webview_layer = "exclude"` with `--web-engine chromium` is the
    // same contradiction as exclude + a manifest web declaration: the
    // package boundary rejects it exactly like build configure does.
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.exclude-chromium",
        .name = "exclude-chromium-demo",
        .version = "1.0.0",
        .webview_layer = "exclude",
    };
    try std.testing.expectError(error.WebViewLayerConflict, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .macos,
        .output_path = ".zig-cache/test-package-web-layer-exclude-chromium",
        .web_engine = .chromium,
    }));
}

/// A minimal Windows executable for web-layer packaging tests: a valid
/// PE header (so the loader-reference scan and the arch sniff both treat
/// it as a real exe) followed by the UTF-16 loader name a web build
/// carries. The COFF machine field stays zero, which the arch sniff
/// reads as x64.
fn testWebLayerPeBytes() [0x80 + "WebView2Loader.dll".len * 2]u8 {
    var bytes = [_]u8{0} ** (0x80 + "WebView2Loader.dll".len * 2);
    bytes[0] = 'M';
    bytes[1] = 'Z';
    std.mem.writeInt(u32, bytes[0x3c..0x40], 0x40, .little);
    bytes[0x40] = 'P';
    bytes[0x41] = 'E';
    for ("WebView2Loader.dll", 0..) |ch, index| {
        bytes[0x80 + index * 2] = ch;
    }
    return bytes;
}

/// A minimal Windows executable with a real optional header for the
/// subsystem tests: MZ + PE + a COFF header declaring a 240-byte
/// optional header, with the Subsystem field set as asked.
fn testSubsystemPeBytes(subsystem: u16) [0x200]u8 {
    var bytes = [_]u8{0} ** 0x200;
    bytes[0] = 'M';
    bytes[1] = 'Z';
    std.mem.writeInt(u32, bytes[0x3c..0x40], 0x40, .little);
    bytes[0x40] = 'P';
    bytes[0x41] = 'E';
    // COFF SizeOfOptionalHeader (PE32+ is 240 bytes).
    std.mem.writeInt(u16, bytes[0x54..0x56], 240, .little);
    // Optional header starts at 0x58; Subsystem sits 68 bytes in.
    std.mem.writeInt(u16, bytes[0x9c..0x9e], subsystem, .little);
    return bytes;
}

test "peSubsystem reads the optional header and refuses non-PE bytes" {
    const gui = testSubsystemPeBytes(2);
    try std.testing.expectEqual(@as(?u16, 2), peSubsystem(&gui));
    const console = testSubsystemPeBytes(3);
    try std.testing.expectEqual(@as(?u16, 3), peSubsystem(&console));
    // The loader-scan fixture has no optional header: no subsystem claim.
    const headerless = testWebLayerPeBytes();
    try std.testing.expectEqual(@as(?u16, null), peSubsystem(&headerless));
    try std.testing.expectEqual(@as(?u16, null), peSubsystem("not a pe"));
}

test "the subsystem probe reads only the headers, so an exe past the old slurp cap still warns" {
    // A console-subsystem exe stretched past readPath's 128 MiB cap
    // (sparse: valid headers, then a hole). The whole-file slurp this
    // probe replaced hit the cap's StreamTooLong, swallowed it as
    // false, and packaged the exe WITHOUT the promised console warning
    // — the bounded header read answers from the first 94-ish bytes and
    // never sees the far end of the file.
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-subsystem-huge";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root);
    const console_bytes = testSubsystemPeBytes(3);
    const path = root ++ "/huge-console.exe";
    try cwd.writeFile(std.testing.io, .{ .sub_path = path, .data = &console_bytes });
    {
        var file = try cwd.openFile(std.testing.io, path, .{ .mode = .read_write });
        defer file.close(std.testing.io);
        try file.setLength(std.testing.io, 128 * 1024 * 1024 + 4096);
    }
    try std.testing.expectEqual(WindowsSubsystem.console, try peSubsystemVerdictAtPath(std.testing.allocator, std.testing.io, path));
}

test "a PE offset past the header ceiling proves nothing and allocates nothing" {
    // An `e_lfanew` claiming the PE header sits 8 MiB into the file is
    // not a real Windows exe (linkers put it right after the DOS stub):
    // the probe answers null before sizing any buffer to the claimed
    // offset — the failing allocator turns any allocation into a test
    // failure — and packaging treats it like non-PE bytes: an unknown
    // verdict, no warning, and never a gui claim.
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-subsystem-offset";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root);
    var bytes = [_]u8{0} ** 0x40;
    bytes[0] = 'M';
    bytes[1] = 'Z';
    std.mem.writeInt(u32, bytes[0x3c..0x40], 8 * 1024 * 1024, .little);
    const path = root ++ "/bogus-offset.exe";
    try cwd.writeFile(std.testing.io, .{ .sub_path = path, .data = &bytes });
    try std.testing.expectEqual(WindowsSubsystem.unknown, try peSubsystemVerdictAtPath(std.testing.failing_allocator, std.testing.io, path));
}

test "windows package pins the exe's subsystem: GUI is quiet, console warns in the stats" {
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-subsystem";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets");
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.subsystem",
        .name = "subsystem-demo",
        .version = "1.0.0",
    };

    // The exe `native build` installs: GUI subsystem, no console flash —
    // the package carries no console finding.
    const gui_bytes = testSubsystemPeBytes(2);
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/gui.exe", .data = &gui_bytes });
    const gui_stats = try createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .windows,
        .output_path = root ++ "/gui-package",
        .binary_path = root ++ "/gui.exe",
        .assets_dir = root ++ "/assets",
    });
    try std.testing.expectEqual(@as(?WindowsSubsystem, .gui), gui_stats.windows_subsystem);
    const gui_report = try readPath(std.testing.allocator, std.testing.io, root ++ "/gui-package/package-manifest.zon");
    defer std.testing.allocator.free(gui_report);
    try std.testing.expect(std.mem.indexOf(u8, gui_report, ".subsystem = \"gui\"") != null);

    // A stale or hand-built console-subsystem exe: packaged (the app
    // still works), but the stats carry the finding the warning teaches.
    const console_bytes = testSubsystemPeBytes(3);
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/console.exe", .data = &console_bytes });
    const console_stats = try createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .windows,
        .output_path = root ++ "/console-package",
        .binary_path = root ++ "/console.exe",
        .assets_dir = root ++ "/assets",
    });
    try std.testing.expectEqual(@as(?WindowsSubsystem, .console), console_stats.windows_subsystem);
    const console_report = try readPath(std.testing.allocator, std.testing.io, root ++ "/console-package/package-manifest.zon");
    defer std.testing.allocator.free(console_report);
    try std.testing.expect(std.mem.indexOf(u8, console_report, ".subsystem = \"console\"") != null);
}

test "a binary the probe proves nothing about reports subsystem unknown, never gui" {
    // The parse failing is not evidence of a GUI exe: non-PE bytes and a
    // PE truncated before its optional header both earn an honest
    // "unknown" in the stats and report — the old bool verdict folded
    // these into false and the report affirmatively claimed "gui".
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-subsystem-unknown";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets");
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.subsystem-unknown",
        .name = "subsystem-unknown-demo",
        .version = "1.0.0",
    };

    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/not-a-pe.exe", .data = "not a pe at all" });
    const full_bytes = testSubsystemPeBytes(3);
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/truncated.exe", .data = full_bytes[0..0x50] });
    const fixtures = [_]struct { binary: []const u8, output: []const u8 }{
        .{ .binary = root ++ "/not-a-pe.exe", .output = root ++ "/not-a-pe-package" },
        .{ .binary = root ++ "/truncated.exe", .output = root ++ "/truncated-package" },
    };
    for (fixtures) |fixture| {
        const stats = try createPackage(std.testing.allocator, std.testing.io, .{
            .metadata = metadata,
            .target = .windows,
            .output_path = fixture.output,
            .binary_path = fixture.binary,
            .assets_dir = root ++ "/assets",
        });
        try std.testing.expectEqual(@as(?WindowsSubsystem, .unknown), stats.windows_subsystem);
        const report_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/package-manifest.zon", .{fixture.output});
        defer std.testing.allocator.free(report_path);
        const report = try readPath(std.testing.allocator, std.testing.io, report_path);
        defer std.testing.allocator.free(report);
        try std.testing.expect(std.mem.indexOf(u8, report, ".subsystem = \"unknown\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, report, ".subsystem = \"gui\"") == null);
    }

    // A subsystem the check does not model (1 = native) parses fine but
    // still proves nothing about console-vs-GUI posture.
    const native_bytes = testSubsystemPeBytes(1);
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/native.exe", .data = &native_bytes });
    try std.testing.expectEqual(WindowsSubsystem.unknown, try peSubsystemVerdictAtPath(std.testing.allocator, std.testing.io, root ++ "/native.exe"));
}

test "package --web-layer include on a canvas manifest stages the loader and names the flag" {
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-web-layer-include-flag";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets");
    // The exe a `zig build package -Dweb-layer=include` graph produces on
    // a canvas manifest: a real PE that references the loader.
    const exe_bytes = testWebLayerPeBytes();
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/app.exe", .data = &exe_bytes });

    const capabilities = [_][]const u8{ "native_views", "gpu_surfaces" };
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.canvas",
        .name = "canvas-demo",
        .version = "1.0.0",
        .capabilities = &capabilities,
    };

    // The loader copy resolves the framework root from the environment.
    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();
    try env_map.put("NATIVE_SDK_PATH", ".");

    const stats = try createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .windows,
        .output_path = root ++ "/demo-windows",
        .binary_path = root ++ "/app.exe",
        .assets_dir = root ++ "/assets",
        .web_layer_setting = .include,
        .env_map = &env_map,
    });
    try std.testing.expect(stats.web_layer.?.enabled);
    try std.testing.expectEqual(manifest_tool.WebLayerReason.declared_include, stats.web_layer.?.reason);

    // The loader is staged next to the binary, exactly like a manifest
    // that declares web use.
    var dir = try cwd.openDir(std.testing.io, root ++ "/demo-windows", .{});
    defer dir.close(std.testing.io);
    var loader = try dir.openFile(std.testing.io, "bin/WebView2Loader.dll", .{});
    loader.close(std.testing.io);

    // The report names the flag as the cause, not app.zon.
    const report = try readPath(std.testing.allocator, std.testing.io, root ++ "/demo-windows/package-manifest.zon");
    defer std.testing.allocator.free(report);
    try std.testing.expect(std.mem.indexOf(u8, report, ".web_layer = \"webview2 (declared: --web-layer include)\"") != null);
}

test "package --web-layer exclude on a web manifest is the same refused conflict" {
    const capabilities = [_][]const u8{"webview"};
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.flag-conflict",
        .name = "flag-conflict-demo",
        .version = "1.0.0",
        .capabilities = &capabilities,
    };
    try std.testing.expectError(error.WebViewLayerConflict, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .windows,
        .output_path = ".zig-cache/test-package-web-layer-flag-conflict",
        .web_layer_setting = .exclude,
    }));
}

test "package forwarded include on a web manifest keeps the manifest's reason" {
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-web-layer-forwarded-include";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets");

    // The build graphs forward `--web-layer include` for every web app;
    // the verdict must keep reporting the manifest's own declaration, so
    // graph-driven and hand-run packages read identically.
    const capabilities = [_][]const u8{"webview"};
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.forwarded",
        .name = "forwarded-demo",
        .version = "1.0.0",
        .capabilities = &capabilities,
    };
    const stats = try createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .windows,
        .output_path = root ++ "/demo-windows",
        .assets_dir = root ++ "/assets",
        .web_layer_setting = .include,
    });
    try std.testing.expect(stats.web_layer.?.enabled);
    try std.testing.expectEqual(manifest_tool.WebLayerReason.capability, stats.web_layer.?.reason);
}

test "package refuses to strip the loader from an exe that references it" {
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-web-layer-mismatch";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets");
    const exe_bytes = testWebLayerPeBytes();
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/app.exe", .data = &exe_bytes });

    // A loader-referencing exe (built with the web layer) packaged under
    // a native-only decision would ship broken webviews: refused, with
    // `--web-layer include` as the way out. Non-PE payloads (the other
    // tests' fake binaries) prove nothing and stay packageable.
    const capabilities = [_][]const u8{ "native_views", "gpu_surfaces" };
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.mismatch",
        .name = "mismatch-demo",
        .version = "1.0.0",
        .capabilities = &capabilities,
    };
    try std.testing.expectError(error.WebViewLayerMismatch, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .windows,
        .output_path = root ++ "/demo-windows",
        .binary_path = root ++ "/app.exe",
        .assets_dir = root ++ "/assets",
    }));
}

/// A minimal but structurally valid ELF64 executable for the WebKitGTK
/// scan: one .dynstr, one .dynamic with a single DT_NEEDED naming
/// `needed_lib`, and one .dynsym whose single real symbol is named
/// `symbol_name` — the two evidence channels the Linux web-layer guard
/// reads. Caller frees.
fn testWebLayerElfBytes(gpa: std.mem.Allocator, needed_lib: []const u8, symbol_name: []const u8) ![]u8 {
    const dynstr_offset: u64 = 0x100;
    const dynamic_offset: u64 = 0x180;
    const dynsym_offset: u64 = 0x1c0;
    const shdr_offset: u64 = 0x200;
    const bytes = try gpa.alloc(u8, 0x2c0);
    @memset(bytes, 0);

    // ELF header: magic, ELFCLASS64, little endian, section table.
    @memcpy(bytes[0..4], "\x7fELF");
    bytes[4] = 2;
    bytes[5] = 1;
    std.mem.writeInt(u64, bytes[0x28..0x30], shdr_offset, .little);
    std.mem.writeInt(u16, bytes[0x3a..0x3c], 0x40, .little);
    std.mem.writeInt(u16, bytes[0x3c..0x3e], 3, .little);

    // .dynstr: "\0<needed_lib>\0<symbol_name>\0".
    const lib_name_offset: u64 = 1;
    const symbol_name_offset: u64 = 1 + needed_lib.len + 1;
    const dynstr_len: u64 = symbol_name_offset + symbol_name.len + 1;
    @memcpy(bytes[@intCast(dynstr_offset + lib_name_offset)..][0..needed_lib.len], needed_lib);
    @memcpy(bytes[@intCast(dynstr_offset + symbol_name_offset)..][0..symbol_name.len], symbol_name);

    // .dynamic: DT_NEEDED -> needed_lib, then DT_NULL.
    std.mem.writeInt(u64, bytes[@intCast(dynamic_offset)..][0..8], 1, .little); // DT_NEEDED
    std.mem.writeInt(u64, bytes[@intCast(dynamic_offset + 8)..][0..8], lib_name_offset, .little);

    // .dynsym: the null symbol, then one named symbol.
    std.mem.writeInt(u32, bytes[@intCast(dynsym_offset + 24)..][0..4], @intCast(symbol_name_offset), .little);

    // Section headers: [0] .dynstr (SHT_STRTAB), [1] .dynamic, [2] .dynsym.
    const shdr = struct {
        fn write(buffer: []u8, base: u64, index: u64, sh_type: u32, link: u32, offset: u64, size: u64, entsize: u64) void {
            const header = buffer[@intCast(base + index * 0x40)..][0..0x40];
            std.mem.writeInt(u32, header[0x04..0x08], sh_type, .little);
            std.mem.writeInt(u64, header[0x18..0x20], offset, .little);
            std.mem.writeInt(u64, header[0x20..0x28], size, .little);
            std.mem.writeInt(u32, header[0x28..0x2c], link, .little);
            std.mem.writeInt(u64, header[0x38..0x40], entsize, .little);
        }
    };
    shdr.write(bytes, shdr_offset, 0, 3, 0, dynstr_offset, dynstr_len, 0);
    shdr.write(bytes, shdr_offset, 1, 6, 0, dynamic_offset, 32, 16);
    shdr.write(bytes, shdr_offset, 2, 11, 0, dynsym_offset, 48, 24);
    return bytes;
}

test "the linux web-layer scan reads DT_NEEDED and dynamic symbols" {
    const gpa = std.testing.allocator;
    // The library link is evidence on its own.
    const linked = try testWebLayerElfBytes(gpa, "libwebkitgtk-6.0.so.4", "gtk_init");
    defer gpa.free(linked);
    try std.testing.expect(elfBytesReferenceWebKitGtk(linked));
    // So is a lone webkit_/jsc_ dynamic symbol (a hand-linked binary
    // that dodged the DT_NEEDED entry still calls into WebKit).
    const symboled = try testWebLayerElfBytes(gpa, "libgtk-4.so.1", "webkit_web_view_new");
    defer gpa.free(symboled);
    try std.testing.expect(elfBytesReferenceWebKitGtk(symboled));
    const jsc = try testWebLayerElfBytes(gpa, "libgtk-4.so.1", "jsc_value_to_string");
    defer gpa.free(jsc);
    try std.testing.expect(elfBytesReferenceWebKitGtk(jsc));
    // A WebKit-free GTK binary scans clean, and a non-ELF payload
    // proves nothing (stays packageable), mirroring the PE probe.
    const clean = try testWebLayerElfBytes(gpa, "libgtk-4.so.1", "gtk_init");
    defer gpa.free(clean);
    try std.testing.expect(!elfBytesReferenceWebKitGtk(clean));
    try std.testing.expect(!elfBytesReferenceWebKitGtk("not an executable"));
}

test "package refuses to strip WebKitGTK from a Linux binary that links it" {
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-web-layer-linux-mismatch";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets");
    const elf_bytes = try testWebLayerElfBytes(std.testing.allocator, "libwebkitgtk-6.0.so.4", "webkit_web_view_new");
    defer std.testing.allocator.free(elf_bytes);
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/app", .data = elf_bytes });

    // A WebKitGTK-linking binary (built with the web layer) packaged
    // under a native-only decision would ship broken webviews AND a
    // libwebkitgtk runtime requirement the package claims not to have:
    // refused, with `--web-layer include` as the way out.
    const capabilities = [_][]const u8{ "native_views", "gpu_surfaces" };
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.linux-mismatch",
        .name = "linux-mismatch-demo",
        .version = "1.0.0",
        .capabilities = &capabilities,
    };
    try std.testing.expectError(error.WebViewLayerMismatch, createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .linux,
        .output_path = root ++ "/demo-linux",
        .binary_path = root ++ "/app",
        .assets_dir = root ++ "/assets",
    }));
}

test "native-only linux package accepts a WebKit-free ELF and reports web layer none" {
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-web-layer-linux-clean";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets");
    const elf_bytes = try testWebLayerElfBytes(std.testing.allocator, "libgtk-4.so.1", "gtk_init");
    defer std.testing.allocator.free(elf_bytes);
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/app", .data = elf_bytes });

    const capabilities = [_][]const u8{ "native_views", "gpu_surfaces" };
    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.linux-clean",
        .name = "linux-clean-demo",
        .version = "1.0.0",
        .capabilities = &capabilities,
    };
    const stats = try createPackage(std.testing.allocator, std.testing.io, .{
        .metadata = metadata,
        .target = .linux,
        .output_path = root ++ "/demo-linux",
        .binary_path = root ++ "/app",
        .assets_dir = root ++ "/assets",
    });
    try std.testing.expect(!stats.web_layer.?.enabled);

    const report = try readPath(std.testing.allocator, std.testing.io, root ++ "/demo-linux/package-manifest.zon");
    defer std.testing.allocator.free(report);
    try std.testing.expect(std.mem.indexOf(u8, report, ".web_layer = \"none (inferred: nothing in app.zon declares web use)\"") != null);
}

// ---------------------------------------------------------------------------
// App icon pipeline tests
// ---------------------------------------------------------------------------

/// Write a solid full-bleed square PNG source for icon tests.
fn writeTestIconSource(gpa: std.mem.Allocator, io: std.Io, path: []const u8, extent: usize) !void {
    const pixels = try gpa.alloc(u8, extent * extent * 4);
    defer gpa.free(pixels);
    var index: usize = 0;
    while (index < extent * extent) : (index += 1) {
        pixels[index * 4 + 0] = 40;
        pixels[index * 4 + 1] = 90;
        pixels[index * 4 + 2] = 220;
        pixels[index * 4 + 3] = 255;
    }
    const encoded = try app_icon_tool.encodePng(gpa, pixels, extent, extent);
    defer gpa.free(encoded);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = encoded });
}

test "macos package generates a full icns family from a png source" {
    const gpa = std.testing.allocator;
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-icon-gen";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets");
    try writeTestIconSource(gpa, std.testing.io, root ++ "/assets/icon.png", 128);

    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.app",
        .name = "demo",
        .version = "1.0.0",
        .icons = &.{root ++ "/assets/icon.png"},
    };
    _ = try createMacosApp(gpa, std.testing.io, .{
        .metadata = metadata,
        .output_path = root ++ "/Demo.app",
        .assets_dir = root ++ "/assets",
    });

    const icns = try readPath(gpa, std.testing.io, root ++ "/Demo.app/Contents/Resources/AppIcon.icns");
    defer gpa.free(icns);
    var iterator = app_icon_tool.IcnsIterator.init(icns) orelse return error.TestUnexpectedResult;
    var seen: usize = 0;
    while (iterator.next()) |member| {
        const slot = app_icon_tool.icns_slots[seen];
        try std.testing.expectEqualSlices(u8, &slot.kind, &member.kind);
        switch (slot.payload) {
            .png => {
                const header = app_icon_tool.pngHeader(member.data) orelse return error.TestUnexpectedResult;
                try std.testing.expectEqual(slot.size, header.width);
                try std.testing.expectEqual(slot.size, header.height);
            },
            .argb => {
                const rgba = try app_icon_tool.decodeArgb(gpa, member.data, slot.size, slot.size);
                defer gpa.free(rgba);
                try std.testing.expectEqual(slot.size * slot.size * 4, rgba.len);
            },
        }
        seen += 1;
    }
    try std.testing.expectEqual(app_icon_tool.icns_slots.len, seen);

    // The Info.plist references the generated name, not the source name.
    const plist = try readPath(gpa, std.testing.io, root ++ "/Demo.app/Contents/Info.plist");
    defer gpa.free(plist);
    try std.testing.expect(std.mem.indexOf(u8, plist, "AppIcon.icns") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "icon.png") == null);
}

test "a prebuilt icns wins untouched over a png source" {
    const gpa = std.testing.allocator;
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-icon-precedence";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets");
    try writeTestIconSource(gpa, std.testing.io, root ++ "/assets/icon.png", 64);
    const prebuilt = "icns\x00\x00\x00\x0cJUNK";
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/assets/icon.icns", .data = prebuilt });

    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.app",
        .name = "demo",
        .version = "1.0.0",
        // Source listed FIRST: the prebuilt .icns must still win.
        .icons = &.{ root ++ "/assets/icon.png", root ++ "/assets/icon.icns" },
    };
    _ = try createMacosApp(gpa, std.testing.io, .{
        .metadata = metadata,
        .output_path = root ++ "/Demo.app",
        .assets_dir = root ++ "/assets",
    });

    const copied = try readPath(gpa, std.testing.io, root ++ "/Demo.app/Contents/Resources/icon.icns");
    defer gpa.free(copied);
    try std.testing.expectEqualStrings(prebuilt, copied);
}

test "macos package without icons ships the default icon" {
    const gpa = std.testing.allocator;
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-icon-default";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets");

    const metadata: manifest_tool.Metadata = .{ .id = "dev.example.app", .name = "demo", .version = "1.0.0" };
    _ = try createMacosApp(gpa, std.testing.io, .{
        .metadata = metadata,
        .output_path = root ++ "/Demo.app",
        .assets_dir = root ++ "/assets",
    });
    const icns = try readPath(gpa, std.testing.io, root ++ "/Demo.app/Contents/Resources/AppIcon.icns");
    defer gpa.free(icns);
    try std.testing.expect(app_icon_tool.IcnsIterator.init(icns) != null);
}

test "a non-square icon source fails packaging with the teaching error" {
    const gpa = std.testing.allocator;
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-icon-nonsquare";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets");
    const pixels = try gpa.alloc(u8, 6 * 4 * 4);
    defer gpa.free(pixels);
    @memset(pixels, 255);
    const encoded = try app_icon_tool.encodePng(gpa, pixels, 6, 4);
    defer gpa.free(encoded);
    try cwd.writeFile(std.testing.io, .{ .sub_path = root ++ "/assets/icon.png", .data = encoded });

    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.app",
        .name = "demo",
        .version = "1.0.0",
        .icons = &.{root ++ "/assets/icon.png"},
    };
    try std.testing.expectError(error.InvalidIconSource, createMacosApp(gpa, std.testing.io, .{
        .metadata = metadata,
        .output_path = root ++ "/Demo.app",
        .assets_dir = root ++ "/assets",
    }));
}

test "linux artifact installs the hicolor icon size set" {
    const gpa = std.testing.allocator;
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-icon-linux";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets");
    try writeTestIconSource(gpa, std.testing.io, root ++ "/assets/icon.png", 64);

    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.app",
        .name = "demo",
        .version = "1.0.0",
        .icons = &.{root ++ "/assets/icon.png"},
    };
    _ = try createPackage(gpa, std.testing.io, .{
        .metadata = metadata,
        .target = .linux,
        .output_path = root ++ "/demo-linux",
        .assets_dir = root ++ "/assets",
    });

    inline for (app_icon_tool.linux_sizes) |size| {
        const icon_path = try std.fmt.allocPrint(gpa, "{s}/demo-linux/share/icons/hicolor/{d}x{d}/apps/app-icon.png", .{ root, size, size });
        defer gpa.free(icon_path);
        const encoded = try readPath(gpa, std.testing.io, icon_path);
        defer gpa.free(encoded);
        const header = app_icon_tool.pngHeader(encoded) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, size), header.width);
        try std.testing.expectEqual(@as(usize, size), header.height);
    }
}

test "windows artifact gets a generated multi-size ico" {
    const gpa = std.testing.allocator;
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-icon-windows";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets");
    try writeTestIconSource(gpa, std.testing.io, root ++ "/assets/icon.png", 64);

    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.app",
        .name = "demo",
        .version = "1.0.0",
        .icons = &.{root ++ "/assets/icon.png"},
    };
    _ = try createPackage(gpa, std.testing.io, .{
        .metadata = metadata,
        .target = .windows,
        .output_path = root ++ "/demo-windows",
        .assets_dir = root ++ "/assets",
    });

    const ico = try readPath(gpa, std.testing.io, root ++ "/demo-windows/app-icon.ico");
    defer gpa.free(ico);
    var iterator = app_icon_tool.IcoIterator.init(ico) orelse return error.TestUnexpectedResult;
    var seen: usize = 0;
    while (iterator.next()) |entry| {
        try std.testing.expectEqual(app_icon_tool.ico_sizes[seen], entry.size);
        const header = app_icon_tool.pngHeader(entry.data) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(app_icon_tool.ico_sizes[seen], header.width);
        seen += 1;
    }
    try std.testing.expectEqual(app_icon_tool.ico_sizes.len, seen);
}

test "ios artifact carries the asset-catalog icon set" {
    const gpa = std.testing.allocator;
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-icon-ios";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets");
    try writeTestIconSource(gpa, std.testing.io, root ++ "/assets/icon.png", 64);

    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.app",
        .name = "demo",
        .version = "1.0.0",
        .icons = &.{root ++ "/assets/icon.png"},
    };
    _ = try createPackage(gpa, std.testing.io, .{
        .metadata = metadata,
        .target = .ios,
        .output_path = root ++ "/demo-ios",
        .assets_dir = root ++ "/assets",
    });

    const contents = try readPath(gpa, std.testing.io, root ++ "/demo-ios/Assets.xcassets/AppIcon.appiconset/Contents.json");
    defer gpa.free(contents);
    try std.testing.expect(std.mem.indexOf(u8, contents, "1024x1024") != null);
    const icon = try readPath(gpa, std.testing.io, root ++ "/demo-ios/Assets.xcassets/AppIcon.appiconset/AppIcon.png");
    defer gpa.free(icon);
    const header = app_icon_tool.pngHeader(icon) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(app_icon_tool.ios_icon_size, header.width);
}

test "android artifact carries launcher mipmaps and references them" {
    const gpa = std.testing.allocator;
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-package-icon-android";
    try cwd.deleteTree(std.testing.io, root);
    defer cwd.deleteTree(std.testing.io, root) catch {};
    try cwd.createDirPath(std.testing.io, root ++ "/assets");
    try writeTestIconSource(gpa, std.testing.io, root ++ "/assets/icon.png", 64);

    const metadata: manifest_tool.Metadata = .{
        .id = "dev.example.app",
        .name = "demo",
        .version = "1.0.0",
        .icons = &.{root ++ "/assets/icon.png"},
    };
    _ = try createPackage(gpa, std.testing.io, .{
        .metadata = metadata,
        .target = .android,
        .output_path = root ++ "/demo-android",
        .assets_dir = root ++ "/assets",
    });

    inline for (app_icon_tool.android_densities) |density| {
        const icon_path = try std.fmt.allocPrint(gpa, "{s}/demo-android/res/mipmap-{s}/ic_launcher.png", .{ root, density.name });
        defer gpa.free(icon_path);
        const encoded = try readPath(gpa, std.testing.io, icon_path);
        defer gpa.free(encoded);
        const header = app_icon_tool.pngHeader(encoded) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, density.size), header.width);
    }
    const manifest = try readPath(gpa, std.testing.io, root ++ "/demo-android/AndroidManifest.xml");
    defer gpa.free(manifest);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "android:icon=\"@mipmap/ic_launcher\"") != null);
}

test "external programs and resources use the target desktop layout" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "input/nested");
    try tmp.dir.writeFile(io, .{ .sub_path = "input/nested/data", .data = "fixture" });
    try tmp.dir.writeFile(io, .{ .sub_path = "program", .data = "exe" });
    for ([_]PackageTarget{ .windows, .linux, .macos }) |target| {
        const mac = target == .macos;
        if (mac) {
            if (@import("builtin").os.tag != .macos) continue;
            try std.Io.Dir.copyFile(std.Io.Dir.cwd(), "/bin/echo", tmp.dir, "program", io, .{});
        }
        const out = try std.fs.path.join(gpa, &.{ root, @tagName(target) });
        defer gpa.free(out);
        const assets = try std.fs.path.join(gpa, &.{ root, "input" });
        defer gpa.free(assets);
        const stats = try createPackage(gpa, io, .{
            .metadata = .{
                .id = "dev.example.layout",
                .name = "layout",
                .version = "1.0.0",
                .external_bin = &.{.{ .path = "program", .name = "search" }},
                .resources = &.{ .{ .path = "input", .target = "look/up" }, .{ .path = "input/nested/data", .target = "file" } },
            },
            .target = target,
            .project_dir = root,
            .output_path = out,
            .assets_dir = assets,
        });
        try std.testing.expect(!stats.signing_verified);
        const dir = try tmp.dir.openDir(io, @tagName(target), .{});
        defer dir.close(io);
        const binary = try dir.statFile(io, if (mac) "Contents/MacOS/search" else "bin/search", .{});
        if (std.Io.File.Permissions.has_executable_bit) try std.testing.expect(binary.permissions.toMode() & 0o111 != 0);
        var buf: [16]u8 = undefined;
        try std.testing.expectEqualStrings("fixture", try dir.readFile(io, if (mac) "Contents/Resources/look/up/nested/data" else "resources/look/up/nested/data", &buf));
        try std.testing.expectEqualStrings("fixture", try dir.readFile(io, if (mac) "Contents/Resources/file" else "resources/file", &buf));
    }
}

test "Windows resource file collisions use the selected architecture and target casing" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "first", .data = "original" });
    try tmp.dir.writeFile(io, .{ .sub_path = "second", .data = "conflict" });
    const options: PackageOptions = .{
        .target = .windows,
        .metadata = .{ .id = "dev.test", .name = "demo", .version = "1.0.0", .resources = &.{
            .{ .path = "first", .target = "Data/Name", .platforms = &.{"windows"} },
            .{ .path = "second", .target = "data/name", .platforms = &.{"windows-x86_64"} },
        } },
        .project_dir = root,
        .output_path = root,
    };
    for ([_]manifest_tool.PackageArch{ .aarch64, .x86_64 }) |arch| {
        const out = try tmp.dir.createDirPathOpen(io, @tagName(arch), .{});
        defer out.close(io);
        try out.createDirPath(io, "resources");
        try out.createDirPath(io, "bin");
        const result = copyPackageFiles(gpa, io, out, options, .{ .platform = .windows, .arch = arch });
        if (arch == .x86_64) try std.testing.expectError(error.PathAlreadyExists, result) else try result;
        var buffer: [32]u8 = undefined;
        try std.testing.expectEqualStrings("original", try out.readFile(io, "resources/Data/Name", &buffer));
    }
}

test "resources preserve existing SDK files and reject a symlink parent" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "resources/assets");
    try tmp.dir.createDir(io, "bin", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "data", .data = "custom" });
    try tmp.dir.writeFile(io, .{ .sub_path = "resources/assets/taken", .data = "sdk" });
    var options: PackageOptions = .{
        .target = .linux,
        .metadata = .{ .id = "dev.test", .name = "app", .version = "1.0.0", .resources = &.{.{ .path = "data", .target = "assets/taken" }} },
        .output_path = root,
        .project_dir = root,
    };
    try std.testing.expectError(error.PathAlreadyExists, copyPackageFiles(gpa, io, tmp.dir, options, .{ .platform = .linux }));
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("sdk", try tmp.dir.readFile(io, "resources/assets/taken", &buf));
    if (@import("builtin").os.tag != .windows) {
        try tmp.dir.symLink(io, "..", "resources/escape", .{ .is_directory = true });
        options.metadata.resources = &.{.{ .path = "data", .target = "escape/new" }};
        if (copyPackageFiles(gpa, io, tmp.dir, options, .{ .platform = .linux })) return error.ExpectedUnsafeParent else |_| {}
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "new", .{}));
    }
}

test "macOS signs declared code inside out and skips all signing in none mode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, cef_framework_path ++ "/Libraries");
    try tmp.dir.writeFile(io, .{ .sub_path = cef_framework_path ++ "/Libraries/libEGL.dylib", .data = "" });
    var options: PackageOptions = .{
        .metadata = .{ .id = "dev.example.app", .name = "app", .version = "1.0.0", .updates = .{ .feed_url = "https://example.com" }, .external_bin = &.{ .{ .path = "tool", .entitlements = "tool.plist" }, .{ .path = "foreign", .platforms = &.{"linux"} }, .{ .path = "other" } } },
        .output_path = "Example.app",
        .project_dir = "project",
        .service_binary_path = "svc",
        .web_engine = .chromium,
    };
    const no_sign = try macosSigningPlan(arena.allocator(), io, tmp.dir, options);
    try std.testing.expectEqual(0, no_sign.targets.len);
    for ([_]SigningMode{ .adhoc, .identity }) |mode| {
        options.signing = .{ .mode = mode, .identity = "Test identity", .entitlements = "outer.plist" };
        const signing_plan = try macosSigningPlan(arena.allocator(), io, tmp.dir, options);
        const plan = signing_plan.targets;
        try std.testing.expectEqual(2, signing_plan.external_bin_count);
        const paths = [_][]const u8{ "Contents/MacOS/tool", "Contents/MacOS/other", "Contents/MacOS/app_services", cef_framework_path ++ "/Libraries/libEGL.dylib", cef_framework_path, update_helper_path };
        try std.testing.expectEqual(paths.len + 1, plan.len);
        for (plan[0..paths.len], paths) |entry, subpath| {
            const expected = try std.fs.path.resolve(arena.allocator(), &.{ "Example.app", subpath });
            const actual = try std.fs.path.resolve(arena.allocator(), &.{entry.app_path});
            try std.testing.expectEqualStrings(expected, actual);
            try std.testing.expect(entry.hardened_runtime);
        }
        try std.testing.expectEqualStrings("dev.example.app.tool", plan[0].identifier.?);
        try std.testing.expectEqualStrings(try std.fs.path.join(arena.allocator(), &.{ "project", "tool.plist" }), plan[0].entitlements.?);
        try std.testing.expect(plan[1].entitlements == null);
        try std.testing.expectEqualStrings("dev.example.app.native-update", plan[paths.len - 1].identifier.?);
        try std.testing.expectEqualStrings(options.output_path, plan[paths.len].app_path);
        for (plan) |entry| {
            try std.testing.expect(!entry.deep);
            try std.testing.expectEqual(mode == .identity, entry.secure_timestamp);
            try std.testing.expectEqualStrings(if (mode == .identity) "Test identity" else "-", entry.identity);
        }
    }
}

test "an external binary must cover every app architecture" {
    try checkArchitectures("tool", "arm64 x86_64\n", "x86_64 arm64\n");
    try std.testing.expectError(error.MissingMacosArchitecture, checkArchitectures("tool", "arm64 x86_64", "arm64"));
    try std.testing.expectError(error.MissingMacosArchitecture, checkArchitectures("tool", "arm64", "arm64e"));
}

test "macOS usage strings include permissions requested only by a child WebView" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "ask", "allow", "deny" }) |answer| {
        const plist = try macosInfoPlist(allocator, .{
            .id = "dev.example.test",
            .name = "test",
            .version = "1.0.0",
            .webview_permissions = .{ .camera = "deny", .microphone = "deny" },
            .security = .{ .webviews = &.{
                .{ .label = "other", .allowed_origins = &.{"*"} },
                .{ .label = "browser", .allowed_origins = &.{"*"}, .permissions = .{ .camera = answer, .microphone = "deny" } },
            } },
        }, "test", "11.0", .{});
        defer allocator.free(plist);
        try std.testing.expectEqual(!std.mem.eql(u8, answer, "deny"), std.mem.indexOf(u8, plist, "NSCameraUsageDescription") != null);
        try std.testing.expect(std.mem.indexOf(u8, plist, "NSMicrophoneUsageDescription") == null);
    }
}

test "macOS page capture usage follows each permission in bundles and dev builds" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "ask", "allow", "deny" }) |camera| {
        for ([_][]const u8{ "ask", "allow", "deny" }) |mic| {
            const metadata: manifest_tool.Metadata = .{
                .id = "dev.example.test",
                .name = "test",
                .version = "1.0.0",
                .display_name = "R&D",
                .webview_permissions = .{ .camera = camera, .microphone = mic },
            };
            const packaged = try macosInfoPlist(a, metadata, "test", "11.0", .{});
            defer a.free(packaged);
            var dev: std.Io.Writer.Allocating = .init(a);
            defer dev.deinit();
            try macosPrivacy(metadata).write(&dev.writer, true, &.{});
            for ([_][]const u8{ packaged, dev.written() }) |text| {
                try std.testing.expectEqual(!std.mem.eql(u8, camera, "deny"), std.mem.indexOf(u8, text, "R&amp;D uses the camera when a page asks for it.") != null);
                try std.testing.expectEqual(!std.mem.eql(u8, mic, "deny"), std.mem.indexOf(u8, text, "R&amp;D uses the microphone when a page asks for it.") != null);
            }
        }
    }
    var dev: std.Io.Writer.Allocating = .init(a);
    defer dev.deinit();
    const capture: MacosPrivacy = .{ .web_microphone = false, .microphone = true };
    try capture.write(&dev.writer, true, &.{});
    try std.testing.expect(std.mem.indexOf(u8, dev.written(), "This app captures microphone audio when you start recording.") != null);
}

test "Info.plist merges root entries verbatim and replaces all four usage strings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const options: PackageOptions = .{
        .metadata = .{ .id = "dev.example.test", .name = "test", .version = "1.0.0", .macos_info_plist = "custom.plist", .permissions = &.{"system_audio"} },
        .output_path = "unused.app",
        .project_dir = root,
    };
    const entries =
        \\<key>Custom</key><dict><key>CFBundleName</key><array><string>A &amp; B</string><true/></array></dict>
        \\<key>QAProbe</key><integer>  -0x2A</integer>
        \\<key>NSCameraUsageDescription</key><string>Video</string>
        \\<key>NSMicrophoneUsageDescription</key><string>Voice</string>
        \\<key>NSAudioCaptureUsageDescription</key><string>Audio</string>
        \\<key>NSScreenCaptureUsageDescription</key><string>Screen</string>
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "custom.plist", .data = "<plist><dict>" ++ entries ++ "</dict></plist>" });
    const plist = try packagedMacosInfoPlist(a, io, options, "test", "11.0");
    try std.testing.expect(std.mem.indexOf(u8, plist, entries) != null);
    // Parsing the result also checks that none of the defaults was duplicated.
    _ = try xml_plist.parse(a, plist);
    if (@import("builtin").os.tag == .macos) {
        try tmp.dir.writeFile(io, .{ .sub_path = "Info.plist", .data = plist });
        try std.testing.expect(runArchiveCommandQuiet(io, &.{ "plutil", "-lint", "Info.plist" }, root));
    }
}

test "Info.plist passes plutil with every accepted scalar overlay" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const options: PackageOptions = .{
        .metadata = .{ .id = "dev.example.test", .name = "test", .version = "1.0.0", .macos_info_plist = "overlay.plist" },
        .output_path = "unused.app",
        .project_dir = root,
    };
    for (xml_plist.accepted_scalar_entries) |entry| {
        const overlay = try std.fmt.allocPrint(a, "<plist><dict>{s}</dict></plist>", .{entry});
        try tmp.dir.writeFile(io, .{ .sub_path = "overlay.plist", .data = overlay });
        const plist = try packagedMacosInfoPlist(a, io, options, "test", "11.0");
        try std.testing.expect(std.mem.indexOf(u8, plist, entry) != null);
        try tmp.dir.writeFile(io, .{ .sub_path = "Info.plist", .data = plist });
        if (!runArchiveCommandQuiet(io, &.{ "/usr/bin/plutil", "-lint", "Info.plist" }, root)) {
            std.debug.print("plutil rejected packaged entry: {s}\n", .{entry});
            return error.TestUnexpectedResult;
        }
    }
}

test "macOS package writes the merged outer Info.plist in canonical XML1" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "assets");
    try tmp.dir.writeFile(io, .{
        .sub_path = "overlay.plist",
        .data = "<plist><dict><key>Probe</key>  <string>merged</string></dict></plist>",
    });
    _ = try createPackage(a, io, .{
        .target = .macos,
        .metadata = .{ .id = "dev.example.test", .name = "test", .version = "1.0.0", .macos_info_plist = "overlay.plist" },
        .project_dir = root,
        .assets_dir = try std.fs.path.join(a, &.{ root, "assets" }),
        .output_path = try std.fs.path.join(a, &.{ root, "Test.app" }),
        .no_sign = true,
    });
    const path = "Test.app/Contents/Info.plist";
    const packaged = try tmp.dir.readFileAlloc(io, path, a, .unlimited);
    try std.testing.expect(std.mem.indexOf(u8, packaged, "<string>merged</string>") != null);
    try std.testing.expect(runArchiveCommandQuiet(io, &.{ "/usr/bin/plutil", "-convert", "xml1", path }, root));
    try std.testing.expectEqualStrings(try tmp.dir.readFileAlloc(io, path, a, .unlimited), packaged);
}

test "macOS packaging rejects a newline after an overlay integer before signing or staging" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{
        .sub_path = "Info.plist",
        .data =
        \\<plist version="1.0"><dict><key>QAProbe</key><integer>
        \\  7
        \\</integer></dict></plist>
        ,
    });
    for ([_]SigningMode{ .none, .adhoc, .identity }) |mode| {
        try std.testing.expectError(error.InvalidPlist, createPackage(a, io, .{
            .target = .macos,
            .metadata = .{ .id = "dev.example.test", .name = "test", .version = "1.0.0", .macos_info_plist = "Info.plist" },
            .project_dir = root,
            .output_path = try std.fs.path.join(a, &.{ root, "QA.app" }),
            .no_sign = mode == .none,
            .signing = .{ .mode = mode },
        }));
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "QA.app", .{}));
    }
}

test "Info.plist reports managed keys and rejects missing or invalid files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const options: PackageOptions = .{
        .metadata = .{ .id = "dev.example.test", .name = "test", .version = "1.0.0", .macos_info_plist = "input.plist" },
        .output_path = "unused.app",
        .project_dir = try tmp.dir.realPathFileAlloc(io, ".", a),
    };
    try std.testing.expectError(error.FileNotFound, packagedMacosInfoPlist(a, io, options, "test", "11.0"));
    for ([_][]const u8{
        "CFBundleIdentifier",     "CFBundleName",               "CFBundleDisplayName", "CFBundleExecutable", "CFBundleIconFile",         "CFBundleIconName",
        "LSMinimumSystemVersion", "CFBundleShortVersionString", "CFBundleVersion",     "LSUIElement",        "NSHumanReadableCopyright", "CFBundleDocumentTypes",
        "CFBundleURLTypes",       "CFBundlePackageType",
    }) |key| {
        const xml = try std.fmt.allocPrint(a, "<plist><dict><key>{s}</key><string>value</string></dict></plist>", .{key});
        try tmp.dir.writeFile(io, .{ .sub_path = "input.plist", .data = xml });
        try std.testing.expectError(error.ManagedInfoPlistKey, packagedMacosInfoPlist(a, io, options, "test", "11.0"));
    }
    for ([_][]const u8{
        "bplist00", "<plist><array/></plist>", "<plist><dict>", "<plist><dict><key>A</key><true/><key>&#65;</key><false/></dict></plist>",
    }, [_]anyerror{ error.BinaryPlist, error.InvalidPlist, error.InvalidPlist, error.DuplicatePlistKey }) |xml, expected| {
        try tmp.dir.writeFile(io, .{ .sub_path = "input.plist", .data = xml });
        try std.testing.expectError(expected, packagedMacosInfoPlist(a, io, options, "test", "11.0"));
    }
}

test "identity capture entitlements respect deny per device" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var options: PackageOptions = .{
        .metadata = .{ .id = "dev.example.test", .name = "test", .version = "1.0.0" },
        .output_path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "Test.app" }),
        .signing = .{ .mode = .identity, .identity = "Test identity" },
    };
    const camera = "com.apple.security.device.camera";
    const microphone = "com.apple.security.device.audio-input";
    const cwd = std.Io.Dir.cwd();
    for ([_]bool{ false, true }) |deny_camera| {
        for ([_]bool{ false, true }) |deny_mic| {
            options.metadata.webview_permissions.camera = if (deny_camera) "deny" else "ask";
            options.metadata.webview_permissions.microphone = if (deny_mic) "deny" else "allow";
            const path = (try stageAppEntitlements(a, io, options)) orelse {
                try std.testing.expect(deny_camera and deny_mic);
                continue;
            };
            defer cwd.deleteFile(io, path) catch {};
            const staged = try readXmlPlist(a, io, path);
            try std.testing.expectEqual(!deny_camera, staged.keys.contains(camera));
            try std.testing.expectEqual(!deny_mic, staged.keys.contains(microphone));
            try std.testing.expect(!staged.keys.contains("com.apple.security.cs.allow-jit"));
        }
    }
    options.signing.entitlements = "unstaged.entitlements";
    options.metadata.webview_permissions = .{ .camera = "deny", .microphone = "deny" };
    try std.testing.expect(try stageAppEntitlements(a, io, options) == null);
    options.signing.mode = .adhoc;
    options.metadata.webview_permissions = .{};
    try std.testing.expect(try stageAppEntitlements(a, io, options) == null);
}

test "Chromium identity signing stages JIT independently of capture permissions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var options: PackageOptions = .{
        .metadata = .{ .id = "dev.example.test", .name = "test", .version = "1.0.0" },
        .output_path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "Test.app" }),
        .web_engine = .chromium,
        .signing = .{ .mode = .identity, .identity = "Test identity" },
    };
    for ([_]bool{ false, true }) |capture| {
        const policy = if (capture) "ask" else "deny";
        options.metadata.webview_permissions = .{ .camera = policy, .microphone = policy };
        const path = (try stageAppEntitlements(a, io, options)) orelse return error.MissingEntitlements;
        defer std.Io.Dir.cwd().deleteFile(io, path) catch {};
        const staged = try readXmlPlist(a, io, path);
        try std.testing.expect(std.mem.indexOf(u8, staged.entries, "<key>com.apple.security.cs.allow-jit</key><true/>") != null);
        try std.testing.expectEqual(capture, staged.keys.contains("com.apple.security.device.camera"));
        try std.testing.expectEqual(capture, staged.keys.contains("com.apple.security.device.audio-input"));
    }
    options.signing.mode = .adhoc;
    try std.testing.expect(try stageAppEntitlements(a, io, options) == null);
}

test "Chromium identity signing preserves explicit JIT values without duplicate keys" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const options: PackageOptions = .{
        .metadata = .{ .id = "dev.example.test", .name = "test", .version = "1.0.0" },
        .output_path = try std.fs.path.join(a, &.{ root, "Test.app" }),
        .web_engine = .chromium,
        .signing = .{ .mode = .identity, .identity = "Test identity", .entitlements = try std.fs.path.join(a, &.{ root, "custom.plist" }) },
    };
    inline for (.{ true, false }) |enabled| {
        const value = if (enabled) "<true/>" else "<false/>";
        const xml = "<plist><dict><key>com.apple.security.cs.allow-jit</key>" ++ value ++ "</dict></plist>";
        try tmp.dir.writeFile(io, .{ .sub_path = "custom.plist", .data = xml });
        const path = (try stageAppEntitlements(a, io, options)).?;
        defer std.Io.Dir.cwd().deleteFile(io, path) catch {};
        const staged = try readXmlPlist(a, io, path);
        try std.testing.expectEqual(3, staged.keys.count());
        const json = try std.process.run(a, io, .{ .argv = &.{ "/usr/bin/plutil", "-convert", "json", "-o", "-", path } });
        try std.testing.expect(json.term == .exited and json.term.exited == 0);
        const values = try std.json.parseFromSliceLeaky(struct {
            @"com.apple.security.cs.allow-jit": bool,
        }, a, json.stdout, .{ .ignore_unknown_fields = true });
        try std.testing.expectEqual(enabled, values.@"com.apple.security.cs.allow-jit");
    }
}

test "identity capture entitlements normalize app plists without modifying the source" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const input = try std.fs.path.join(a, &.{ root, "app entitlements.plist" });
    const options: PackageOptions = .{
        .metadata = .{ .id = "dev.example.test", .name = "test", .version = "1.0.0" },
        .output_path = try std.fs.path.join(a, &.{ root, "Test.app" }),
        .signing = .{ .mode = .identity, .identity = "Test identity", .entitlements = input },
    };
    const dict = "<plist><dict>";
    const camera = "<key>com.apple.security.device.camera</key>";
    const extra = "<key>Extra</key><string>keep</string>";
    const end = "</dict></plist>";
    const standard = dict ++ camera ++ "<false/>" ++ extra ++ end;
    const Case = struct { xml: []const u8, binary: bool = false, overlay_error: anyerror = error.InvalidPlist };
    for ([_]Case{
        .{ .xml = "\n<?xml version=\"1.0\"?>" ++ standard },
        .{ .xml = "<!-- see --deep -->" ++ standard },
        .{ .xml = "<?xml version=\"1.0\" encoding=\"us-ascii\"?>" ++ standard },
        .{ .xml = dict ++ camera ++ "<false/><key>Extra</key><string id=\"a\">keep</string>" ++ end },
        .{ .xml = dict ++ camera ++ "<true/>" ++ camera ++ "<false/>" ++ extra ++ end, .overlay_error = error.DuplicatePlistKey },
        .{ .xml = standard, .binary = true, .overlay_error = error.BinaryPlist },
    }) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = "app entitlements.plist", .data = case.xml });
        if (case.binary) try std.testing.expect(runArchiveCommandQuiet(io, &.{ "/usr/bin/plutil", "-convert", "binary1", input }, null));
        const source = try readPath(a, io, input);
        try std.testing.expectError(case.overlay_error, xml_plist.parse(a, source));
        const merged = (try stageAppEntitlements(a, io, options)).?;
        defer std.Io.Dir.cwd().deleteFile(io, merged) catch {};
        try std.testing.expect(runArchiveCommandQuiet(io, &.{ "/usr/bin/plutil", "-lint", merged }, null));
        const staged = try readXmlPlist(a, io, merged);
        try std.testing.expectEqual(3, staged.keys.count());
        const json = try std.process.run(a, io, .{ .argv = &.{ "/usr/bin/plutil", "-convert", "json", "-o", "-", merged } });
        try std.testing.expect(json.term == .exited and json.term.exited == 0);
        const values = try std.json.parseFromSliceLeaky(struct {
            @"com.apple.security.device.camera": bool,
            @"com.apple.security.device.audio-input": bool,
            Extra: []const u8,
        }, a, json.stdout, .{});
        try std.testing.expect(!values.@"com.apple.security.device.camera");
        try std.testing.expect(values.@"com.apple.security.device.audio-input");
        try std.testing.expectEqualStrings("keep", values.Extra);
        try std.testing.expectEqualSlices(u8, source, try readPath(a, io, input));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "app entitlements.plist", .data = "<plist><dict><key>Missing</key></dict></plist>" });
    try std.testing.expectError(error.InvalidPlist, stageAppEntitlements(a, io, options));
}
