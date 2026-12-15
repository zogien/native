// This example owns its build: it adds the frontend install/build/dev-server steps and the hand-wired WebView shell that the generated app graph does not provide.
const std = @import("std");

const PlatformOption = enum {
    auto,
    null,
    macos,
    linux,
    windows,
};

const TraceOption = enum {
    off,
    events,
    runtime,
    all,
};

const WebEngineOption = enum {
    system,
    chromium,
};

const WebLayerOption = enum {
    auto,
    include,
    exclude,
};

const PackageTarget = enum {
    macos,
    windows,
    linux,
};

const default_native_sdk_path = "../..";

pub fn build(b: *std.Build) void {
    // -Doptimize is registered by hand (not the std helper) so the
    // graph can tell "unset" from "explicit": run/dev default to
    // Debug for the edit loop, while `zig build package` wraps its own
    // release-shaped exe — the same split `native dev`/`native build`
    // apply. An explicit -Doptimize (or --release) pins both roles.
    const optimize_request = b.option(std.builtin.OptimizeMode, "optimize", "Prioritize performance, safety, or binary size");
    const optimize = optimizeMode(b, optimize_request, .Debug);
    const package_optimize = optimizeMode(b, optimize_request, .ReleaseFast);
    const platform_option = b.option(PlatformOption, "platform", "Desktop backend: auto, null, macos, linux, windows") orelse .auto;
    const trace_option = b.option(TraceOption, "trace", "Trace output: off, events, runtime, all") orelse .events;
    const debug_overlay = b.option(bool, "debug-overlay", "Enable debug overlay output") orelse false;
    const automation_enabled = b.option(bool, "automation", "Enable Native SDK automation artifacts") orelse false;
    const webview_inspection = b.option(bool, "webview-inspect", "Allow inspecting the system WebView: Web Inspector on macOS and Linux, DevTools on Windows (default: Debug builds only)");
    const js_bridge_enabled = b.option(bool, "js-bridge", "Enable optional JavaScript bridge stubs") orelse false;
    const web_engine_override = b.option(WebEngineOption, "web-engine", "Override app.zon web engine: system, chromium");
    const web_layer_override = b.option(WebLayerOption, "web-layer", "Override app.zon webview_layer: auto, include, exclude");
    const cef_dir_override = b.option([]const u8, "cef-dir", "Override CEF root directory for Chromium builds");
    const cef_auto_install_override = b.option(bool, "cef-auto-install", "Override app.zon CEF auto-install setting");
    const package_target = b.option(PackageTarget, "package-target", "Package target: macos, windows, linux") orelse .macos;
    const package_no_sign = b.option(bool, "no-sign", "zig build package: skip signing, including the manifest's Windows sign command") orelse false;
    const native_sdk_path = b.option([]const u8, "native-sdk-path", "Path to the Native SDK framework checkout") orelse default_native_sdk_path;
    const package_optimize_name = @tagName(package_optimize);
    const app_config = appManifestBuildConfig(b);
    const web_engine = web_engine_override orelse app_config.web_engine;
    const target = nativeSdkTarget(b, app_config.minimum_os_version, web_engine == .chromium);
    const selected_platform: PlatformOption = switch (platform_option) {
        .auto => if (target.result.os.tag == .macos) .macos else if (target.result.os.tag == .linux) .linux else if (target.result.os.tag == .windows) .windows else .null,
        else => platform_option,
    };
    if (selected_platform == .macos and target.result.os.tag != .macos) {
        @panic("-Dplatform=macos requires a macOS target");
    }
    if (selected_platform == .linux and target.result.os.tag != .linux) {
        @panic("-Dplatform=linux requires a Linux target");
    }
    if (selected_platform == .windows and target.result.os.tag != .windows) {
        @panic("-Dplatform=windows requires a Windows target");
    }
    const cef_dir = cef_dir_override orelse defaultCefDir(selected_platform, app_config.cef_dir);
    const cef_auto_install = cef_auto_install_override orelse app_config.cef_auto_install;
    if (web_engine == .chromium and selected_platform != .macos) {
        @panic("-Dweb-engine=chromium currently requires -Dplatform=macos");
    }
    const web_layer = resolveWebLayer(app_config, web_engine, web_layer_override);

    const native_sdk_mod = nativeSdkModule(b, target, optimize, native_sdk_path);
    const relational_migrations_source = if (app_config.relational_capability)
        sqliteMigrationsSource(b, native_sdk_path)
    else
        nativeSdkPath(b, native_sdk_path, "src/app_runner/no_migrations.zig");
    const options = b.addOptions();
    options.addOption([]const u8, "platform", switch (selected_platform) {
        .auto => unreachable,
        .null => "null",
        .macos => "macos",
        .linux => "linux",
        .windows => "windows",
    });
    options.addOption([]const u8, "trace", @tagName(trace_option));
    options.addOption([]const u8, "web_engine", @tagName(web_engine));
    options.addOption(bool, "debug_overlay", debug_overlay);
    options.addOption(bool, "automation", automation_enabled);
    // Resolve the default inside each runner so the separate packaged
    // release binary never inherits the development binary's setting.
    options.addOption(?bool, "webview_inspection", webview_inspection);
    options.addOption(bool, "js_bridge", js_bridge_enabled);
    options.addOption(bool, "web_layer", web_layer);
    const options_mod = options.createModule();

    const runner_mod = externalModule(b, target, optimize, native_sdk_path, "src/app_runner/root.zig");
    runner_mod.addImport("native_sdk", native_sdk_mod);
    runner_mod.addImport("build_options", options_mod);
    runner_mod.addImport("app_manifest_zon", appManifestModule(b));
    const migrations_mod = b.createModule(.{ .root_source_file = relational_migrations_source, .target = target, .optimize = optimize });
    migrations_mod.addImport("native_sdk", native_sdk_mod);
    runner_mod.addImport("relational_migrations", migrations_mod);

    const app_mod = localModule(b, target, optimize, "src/main.zig");
    app_mod.addImport("native_sdk", native_sdk_mod);
    app_mod.addImport("runner", runner_mod);
    if (app_config.sqlite_capability) addSqliteEngine(b, app_mod, native_sdk_path);
    addMacosInfoPlist(b, app_mod, target, app_config);
    const exe = b.addExecutable(.{
        .name = app_config.name,
        .root_module = app_mod,
        // Zig 0.16.0's self-hosted x86_64 backend (the Debug default)
        // miscompiles the SysV C calling convention for the long
        // mixed-argument signatures the platform hosts use, shifting
        // stack-passed pointers by one slot (a Debug dev run on
        // x86_64 Linux crashes creating its first shell view). Force
        // LLVM there, mirroring the Native SDK build graph; Release
        // modes already use LLVM, so only Debug changes.
        .use_llvm = useLlvmWorkaround(target),
    });
    // Windows subsystem posture (mirrors the Native SDK build graph):
    // release-shaped exes are GUI-subsystem so the app never flashes a
    // console behind its window; Debug keeps the console for dev logs.
    // Redirected logging still works on GUI exes - only console
    // AUTO-allocation is subsystem-gated. MSVC's CRT enters a GUI exe
    // through WinMain, which Zig apps do not export, so MSVC targets
    // keep the GUI subsystem but enter through mainCRTStartup.
    if (target.result.os.tag == .windows and optimize != .Debug) {
        exe.subsystem = .windows;
        if (target.result.abi == .msvc) exe.entry = .{ .symbol_name = "mainCRTStartup" };
    }
    linkPlatform(b, target, app_mod, exe, selected_platform, web_engine, web_layer, native_sdk_path, cef_dir, cef_auto_install);
    if (target.result.os.tag == .windows) addWindowsResources(b, exe, native_sdk_path, app_config);
    b.installArtifact(exe);

    const frontend_install = b.addSystemCommand(&.{ "npm", "install", "--prefix", "frontend" });
    const frontend_install_step = b.step("frontend-install", "Install frontend dependencies");
    frontend_install_step.dependOn(&frontend_install.step);

    const frontend_build = b.addSystemCommand(&.{ "npm", "--prefix", "frontend", "run", "build" });
    frontend_build.step.dependOn(&frontend_install.step);
    const frontend_step = b.step("frontend-build", "Build the frontend");
    frontend_step.dependOn(&frontend_build.step);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(&frontend_build.step);
    addCefRuntimeRunFiles(b, target, run, exe, web_engine, cef_dir);
    addWebView2RuntimeRunFiles(b, target, run, web_engine, web_layer, native_sdk_path);
    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run.step);

    const dev = b.addSystemCommand(&.{ "native", "dev", "--manifest", "app.zon", "--binary" });
    dev.addFileArg(exe.getEmittedBin());
    addWebView2RuntimeRunFiles(b, target, dev, web_engine, web_layer, native_sdk_path);
    dev.step.dependOn(&exe.step);
    dev.step.dependOn(&frontend_install.step);
    const dev_step = b.step("dev", "Run the frontend dev server and native shell");
    dev_step.dependOn(&dev.step);

    // `zig build package` wraps its own exe: release-shaped by default
    // (ReleaseFast, GUI subsystem on Windows) so the packaged artifact
    // is never a Debug console binary just because the dev loop
    // defaults to Debug. When -Doptimize/--release pinned one mode for
    // everything, the roles agree and the dev exe is reused as-is.
    const package_exe = if (package_optimize == optimize) exe else pkg: {
        const package_sdk_mod = nativeSdkModule(b, target, package_optimize, native_sdk_path);
        const package_runner_mod = externalModule(b, target, package_optimize, native_sdk_path, "src/app_runner/root.zig");
        package_runner_mod.addImport("native_sdk", package_sdk_mod);
        package_runner_mod.addImport("build_options", options_mod);
        package_runner_mod.addImport("app_manifest_zon", appManifestModule(b));
        const package_migrations_mod = b.createModule(.{ .root_source_file = relational_migrations_source, .target = target, .optimize = package_optimize });
        package_migrations_mod.addImport("native_sdk", package_sdk_mod);
        package_runner_mod.addImport("relational_migrations", package_migrations_mod);
        const package_app_mod = localModule(b, target, package_optimize, "src/main.zig");
        package_app_mod.addImport("native_sdk", package_sdk_mod);
        package_app_mod.addImport("runner", package_runner_mod);
        if (app_config.sqlite_capability) addSqliteEngine(b, package_app_mod, native_sdk_path);
        addMacosInfoPlist(b, package_app_mod, target, app_config);
        const built = b.addExecutable(.{
            .name = app_config.name,
            .root_module = package_app_mod,
            // Same self-hosted x86_64 workaround as the dev exe above
            // (only reachable when -Doptimize pins Debug for both roles).
            .use_llvm = useLlvmWorkaround(target),
        });
        // Same subsystem posture as the dev exe above, keyed on this
        // exe's own mode: release-shaped Windows exes are GUI-subsystem.
        if (target.result.os.tag == .windows and package_optimize != .Debug) {
            built.subsystem = .windows;
            if (target.result.abi == .msvc) built.entry = .{ .symbol_name = "mainCRTStartup" };
        }
        linkPlatform(b, target, package_app_mod, built, selected_platform, web_engine, web_layer, native_sdk_path, cef_dir, cef_auto_install);
        if (target.result.os.tag == .windows) addWindowsResources(b, built, native_sdk_path, app_config);
        break :pkg built;
    };

    const package = b.addSystemCommand(&.{
        "native",
        "package",
        "--target",
        @tagName(package_target),
        "--manifest",
        "app.zon",
        "--assets",
        app_config.frontend_dist,
        "--optimize",
        package_optimize_name,
        "--output",
        b.fmt("zig-out/package/{s}-{s}-{s}-{s}{s}", .{ app_config.name, app_config.version, @tagName(package_target), package_optimize_name, packageSuffix(package_target) }),
        "--binary",
    });
    // The CLI resolves SDK-owned package inputs (the vendored WebView2
    // loader) from the framework root; a PATH-resolved `native` could
    // belong to a different checkout than the one this build compiled
    // against, so hand the same root over explicitly.
    package.setEnvironmentVariable("NATIVE_SDK_PATH", b.pathFromRoot(native_sdk_path));
    package.addFileArg(package_exe.getEmittedBin());
    package.addArgs(&.{ "--web-engine", @tagName(web_engine), "--cef-dir", cef_dir });
    // Forward the RESOLVED web-layer decision, never the raw inputs:
    // this graph already decided web vs native-only for the exe it is
    // packaging (app.zon declarations plus -Dweb-layer/-Dweb-engine),
    // and the CLI re-inferring from app.zon alone would miss a
    // flag-driven override. Handing over the decision itself makes
    // exe/package agreement structural.
    package.addArgs(&.{ "--web-layer", if (web_layer) "include" else "exclude" });
    if (cef_auto_install) package.addArg("--cef-auto-install");
    if (app_config.updates_enabled and package_target == .macos and b.graph.host.result.os.tag == .macos) package.addArg("--update-archive");
    // Windows updates reach only installed apps, so an app with updates
    // ships the installer (built with NSIS) beside the archive its feed
    // names.
    if (app_config.updates_enabled and package_target == .windows) package.addArgs(&.{ "--installer", "--update-archive" });
    // A machine without the signing certificate still packages.
    if (package_no_sign) package.addArg("--no-sign");
    package.step.dependOn(&package_exe.step);
    package.step.dependOn(&frontend_build.step);
    const package_step = b.step("package", "Create a local package artifact");
    package_step.dependOn(&package.step);

    const tests = b.addTest(.{ .root_module = app_mod });
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}

// Zig 0.16.0's self-hosted x86_64 backend miscompiles the SysV C
// calling convention for long mixed int/pointer/double signatures
// (the platform hosts' view-create calls) and f32-heavy ones (the
// embed viewport ABI): stack-passed arguments arrive shifted, so a
// Debug x86_64 build crashes at the first platform call that passes
// strings on the stack. Force the LLVM backend on x86_64 until the
// upstream backend is fixed; Release modes already default to LLVM,
// so this only changes Debug builds.
fn useLlvmWorkaround(target: std.Build.ResolvedTarget) ?bool {
    return if (target.result.cpu.arch == .x86_64) true else null;
}
// Also embedded verbatim in the standalone build.zig emitted by native init.
pub const MacosPrivacy = struct {
    const lib = @import("std");

    display_name: []const u8 = "This app",
    web_camera: bool = true,
    web_microphone: bool = true,
    microphone: bool = false,
    system_audio: bool = false,

    pub fn write(self: MacosPrivacy, w: *lib.Io.Writer, dev: bool, custom_keys: []const []const u8) !void {
        const capture_name = if (dev) "This app" else self.display_name;
        if (self.web_camera) try usage(w, custom_keys, "NSCameraUsageDescription", self.display_name, " uses the camera when a page asks for it.");
        if (self.microphone) {
            try usage(w, custom_keys, "NSMicrophoneUsageDescription", capture_name, " captures microphone audio when you start recording.");
        } else if (self.web_microphone) {
            try usage(w, custom_keys, "NSMicrophoneUsageDescription", self.display_name, " uses the microphone when a page asks for it.");
        }
        if (self.system_audio) {
            try usage(w, custom_keys, "NSAudioCaptureUsageDescription", capture_name, " captures system audio when you start recording.");
            try usage(w, custom_keys, "NSScreenCaptureUsageDescription", capture_name, " captures system audio when you start recording.");
        }
    }

    fn usage(w: *lib.Io.Writer, custom_keys: []const []const u8, key: []const u8, name: []const u8, reason: []const u8) !void {
        for (custom_keys) |custom| if (lib.mem.eql(u8, custom, key)) return;
        try w.print("  <key>{s}</key>\n  <string>", .{key});
        try writeEscaped(w, name);
        try w.print("{s}</string>\n", .{reason});
    }

    pub fn writeEscaped(w: *lib.Io.Writer, text: []const u8) !void {
        for (text) |ch| switch (ch) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '"' => try w.writeAll("&quot;"),
            '\'' => try w.writeAll("&apos;"),
            0...8, 11...12, 14...0x1f => return error.InvalidName,
            else => try w.writeByte(ch),
        };
    }

    pub fn embed(self: MacosPrivacy, b: *lib.Build, mod: *lib.Build.Module, dock_visible: bool) void {
        var xml: lib.Io.Writer.Allocating = .init(b.allocator);
        if (!dock_visible) xml.writer.writeAll("  <key>LSUIElement</key>\n  <true/>\n") catch @panic("out of memory");
        self.write(&xml.writer, true, &.{}) catch @panic("could not encode the macOS usage description");
        if (xml.written().len == 0) return;
        const plist = b.fmt("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\"><dict>\n{s}</dict></plist>\n", .{xml.written()});
        // Emit bytes so a display name containing quotes, backslashes or UTF-8
        // cannot change the C source or add a trailing NUL to the section.
        var source: lib.Io.Writer.Allocating = .init(b.allocator);
        source.writer.writeAll("__attribute__((used,section(\"__TEXT,__info_plist\"))) static const unsigned char plist[] = {") catch @panic("out of memory");
        for (plist) |byte| source.writer.print("{d},", .{byte}) catch @panic("out of memory");
        source.writer.writeAll("};\n") catch @panic("out of memory");
        mod.addCSourceFile(.{ .file = b.addWriteFiles().add("native_sdk_macos_info_plist.c", source.written()), .flags = &.{} });
    }
};
/// Bare Mach-O dev executables have no bundle Info.plist. Embed launch
/// policy plus capture usage strings so LaunchServices starts accessory
/// apps without a transient Dock tile and macOS can present consent.
/// Packaged apps receive the richer external plist from the package command.
fn addMacosInfoPlist(b: *std.Build, app_mod: *std.Build.Module, target: std.Build.ResolvedTarget, config: AppManifestBuildConfig) void {
    if (target.result.os.tag != .macos) return;
    config.privacy.embed(b, app_mod, config.dock_visible);
}

/// The app icon and version information compiled into the Windows exe
/// (mirrors the Native SDK build graph; the SDK's
/// src/tooling/windows_resources.zig writes them). Explorer, the
/// taskbar, file properties and Task Manager read them from the .exe,
/// and the Windows host gives windows and the tray the embedded icon
/// when the app's icon_path cannot be loaded. The manifest's publisher,
/// when it names one, is the CompanyName. The icon is the
/// manifest's first .ico, else its first PNG/SVG source, else the
/// SDK's default icon; an entry whose file is missing is skipped. An
/// icon that cannot be used warns and embeds the SDK's default icon;
/// `native package` and `native validate` reject it.
fn addWindowsResources(b: *std.Build, exe: *std.Build.Step.Compile, native_sdk_path: []const u8, config: AppManifestBuildConfig) void {
    const host = b.graph.host;
    const geometry_mod = b.createModule(.{ .root_source_file = nativeSdkPath(b, native_sdk_path, "src/primitives/geometry/root.zig"), .target = host, .optimize = .Debug });
    const app_icon_mod = b.createModule(.{ .root_source_file = nativeSdkPath(b, native_sdk_path, "src/primitives/canvas/app_icon.zig"), .target = host, .optimize = .Debug });
    app_icon_mod.addImport("geometry", geometry_mod);
    const tool_mod = b.createModule(.{ .root_source_file = nativeSdkPath(b, native_sdk_path, "src/tooling/windows_resources.zig"), .target = host, .optimize = .Debug });
    tool_mod.addImport("app_icon", app_icon_mod);
    const tool = b.addExecutable(.{ .name = "native-sdk-windows-resources", .root_module = tool_mod });
    const run = b.addRunArtifact(tool);
    const out = run.addOutputDirectoryArg("windows-resources");
    run.addFileArg(windowsIconSource(b, native_sdk_path, config.icons));
    run.addFileArg(nativeSdkPath(b, native_sdk_path, "assets/icon.ico"));
    run.addArgs(&.{ config.name, config.display_name, config.version });
    if (config.publisher) |publisher| {
        if (publisher.len > 0) run.addArg(publisher);
    }
    exe.root_module.addWin32ResourceFile(.{ .file = out.path(b, "app.rc") });
}

fn windowsIconSource(b: *std.Build, native_sdk_path: []const u8, icons: []const []const u8) std.Build.LazyPath {
    const preference = [_][]const []const u8{ &.{".ico"}, &.{ ".png", ".svg" } };
    for (preference) |extensions| {
        for (icons) |icon| {
            if (std.fs.path.isAbsolute(icon)) continue;
            const matches = for (extensions) |extension| {
                if (icon.len >= extension.len and std.ascii.eqlIgnoreCase(icon[icon.len - extension.len ..], extension)) break true;
            } else false;
            if (!matches) continue;
            b.build_root.handle.access(b.graph.io, icon, .{}) catch continue;
            return b.path(icon);
        }
    }
    return nativeSdkPath(b, native_sdk_path, "assets/icon.ico");
}

// Resolve the optimize mode for one exe role (mirrors the Native SDK
// build graph): an explicit -Doptimize wins for every role, --release
// resolves through zig's release_mode, and only when neither was
// passed does the role keep its own default — Debug for the dev loop,
// ReleaseFast for the exe `zig build package` wraps.
fn optimizeMode(b: *std.Build, requested: ?std.builtin.OptimizeMode, default_mode: std.builtin.OptimizeMode) std.builtin.OptimizeMode {
    if (requested) |mode| return mode;
    return switch (b.release_mode) {
        .off => default_mode,
        .any, .fast => .ReleaseFast,
        .safe => .ReleaseSafe,
        .small => .ReleaseSmall,
    };
}

fn nativeSdkTarget(b: *std.Build, minimum_os_version: MinimumOsVersion, chromium: bool) std.Build.ResolvedTarget {
    const minimum = macosMinimum(minimum_os_version, chromium);
    const target = b.standardTargetOptions(.{});
    if (target.result.os.tag != .macos) return target;

    if (b.sysroot == null) {
        b.sysroot = macosSdkPath(b) orelse b.sysroot;
    }

    var query = target.query;
    query.os_tag = .macos;
    query.os_version_min = .{ .semver = minimum };
    return b.resolveTargetQuery(query);
}

/// `minimum_os_version` in app.zon. Only `macos` is configurable;
/// `native validate` explains the other keys.
const MinimumOsVersion = struct {
    macos: ?[]const u8 = null,
    windows: ?[]const u8 = null,
    linux: ?[]const u8 = null,
    ios: ?[]const u8 = null,
    android: ?[]const u8 = null,
};

/// The Native SDK's macOS floors when this app was created: the
/// system engine's, and the Chromium engine's (its CEF framework).
const sdk_macos_floor = "11.0";
const chromium_macos_floor = "12.0";

/// The macOS deployment target: the declared `minimum_os_version.macos`,
/// or the engine's floor. A declaration below the floor is an error.
fn macosMinimum(settings: MinimumOsVersion, chromium: bool) std.SemanticVersion {
    if (settings.windows != null) @panic("minimum_os_version.windows is unsupported. Use installer.webview2_min_version for the WebView2 runtime");
    if (settings.linux != null) @panic("minimum_os_version.linux is unsupported. Build on the oldest target Linux distribution");
    if (settings.ios != null) @panic("minimum_os_version.ios is not supported yet");
    if (settings.android != null) @panic("minimum_os_version.android is not supported yet");
    const floor = if (chromium) chromium_macos_floor else sdk_macos_floor;
    const text = settings.macos orelse floor;
    const version = std.Target.Query.parseVersion(text) catch @panic("minimum_os_version.macos must be a numeric major.minor or major.minor.patch version representable in Mach-O");
    var parts = std.mem.splitScalar(u8, text, '.');
    while (parts.next()) |part| {
        if (part.len == 0 or (part.len > 1 and part[0] == '0')) @panic("minimum_os_version.macos must be a numeric major.minor or major.minor.patch version representable in Mach-O");
        for (part) |c| if (!std.ascii.isDigit(c)) @panic("minimum_os_version.macos must be a numeric major.minor or major.minor.patch version representable in Mach-O");
    }
    if (version.major > 65535 or version.minor > 255 or version.patch > 255) @panic("minimum_os_version.macos must be a numeric major.minor or major.minor.patch version representable in Mach-O");
    if (version.order(std.Target.Query.parseVersion(floor) catch unreachable) == .lt)
        @panic(if (chromium) "the Chromium engine requires macOS 12.0 or later" else "the SDK requires macOS 11.0 or later");
    return version;
}

fn macosDeploymentFlag(b: *std.Build, target: std.Build.ResolvedTarget) []const u8 {
    return b.fmt("-mmacosx-version-min={f}", .{target.result.os.version_range.semver.min});
}

fn macosSdkPath(b: *std.Build) ?[]const u8 {
    if (b.graph.environ_map.get("SDKROOT")) |sdkroot| {
        if (sdkroot.len > 0) return sdkroot;
    }

    const result = std.process.run(b.allocator, b.graph.io, .{
        .argv = &.{ "xcrun", "--sdk", "macosx", "--show-sdk-path" },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return null;
    defer b.allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        b.allocator.free(result.stdout);
        return null;
    }
    return std.mem.trimEnd(u8, result.stdout, "\r\n");
}

fn localModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, path: []const u8) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path(path),
        .target = target,
        .optimize = optimize,
    });
}

fn nativeSdkPath(b: *std.Build, native_sdk_path: []const u8, sub_path: []const u8) std.Build.LazyPath {
    return .{ .cwd_relative = b.pathJoin(&.{ native_sdk_path, sub_path }) };
}

/// The compile flags shared by every Windows host C++ source. Zig
/// compiles C++ with UBSan in Debug and ReleaseSafe; for the MSVC
/// ABI the host objects also carry UCRT and MSVC STL inline
/// functions written for a compiler without UBSan, and the SDK's
/// ignorelist exempts each from the one check it trips.
fn windowsHostCxxFlags(b: *std.Build, native_sdk_path: []const u8, target: std.Build.ResolvedTarget, extra: []const []const u8) []const []const u8 {
    var flags: std.ArrayList([]const u8) = .empty;
    flags.append(b.allocator, "-std=c++17") catch @panic("OOM");
    if (target.result.abi == .msvc) {
        const ignorelist = b.pathFromRoot(b.pathJoin(&.{ native_sdk_path, "src/platform/windows/ubsan_vendor_ignorelist.txt" }));
        flags.append(b.allocator, b.fmt("-fsanitize-ignorelist={s}", .{ignorelist})) catch @panic("OOM");
    }
    flags.appendSlice(b.allocator, extra) catch @panic("OOM");
    return flags.items;
}

fn nativeSdkModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, native_sdk_path: []const u8) *std.Build.Module {
    const geometry_mod = externalModule(b, target, optimize, native_sdk_path, "src/primitives/geometry/root.zig");
    const assets_mod = externalModule(b, target, optimize, native_sdk_path, "src/primitives/assets/root.zig");
    const app_dirs_mod = externalModule(b, target, optimize, native_sdk_path, "src/primitives/app_dirs/root.zig");
    const trace_mod = externalModule(b, target, optimize, native_sdk_path, "src/primitives/trace/root.zig");
    const app_manifest_mod = externalModule(b, target, optimize, native_sdk_path, "src/primitives/app_manifest/root.zig");
    const diagnostics_mod = externalModule(b, target, optimize, native_sdk_path, "src/primitives/diagnostics/root.zig");
    const platform_info_mod = externalModule(b, target, optimize, native_sdk_path, "src/primitives/platform_info/root.zig");
    const json_mod = externalModule(b, target, optimize, native_sdk_path, "src/primitives/json/root.zig");
    const canvas_mod = externalModule(b, target, optimize, native_sdk_path, "src/primitives/canvas/root.zig");
    canvas_mod.addImport("geometry", geometry_mod);
    canvas_mod.addImport("json", json_mod);
    const debug_mod = externalModule(b, target, optimize, native_sdk_path, "src/debug/root.zig");
    debug_mod.addImport("app_dirs", app_dirs_mod);
    debug_mod.addImport("trace", trace_mod);

    const native_sdk_mod = externalModule(b, target, optimize, native_sdk_path, "src/root.zig");
    native_sdk_mod.addIncludePath(nativeSdkPath(b, native_sdk_path, "third_party/sqlite"));
    native_sdk_mod.addImport("geometry", geometry_mod);
    native_sdk_mod.addImport("assets", assets_mod);
    native_sdk_mod.addImport("app_dirs", app_dirs_mod);
    native_sdk_mod.addImport("trace", trace_mod);
    native_sdk_mod.addImport("app_manifest", app_manifest_mod);
    native_sdk_mod.addImport("diagnostics", diagnostics_mod);
    native_sdk_mod.addImport("platform_info", platform_info_mod);
    native_sdk_mod.addImport("json", json_mod);
    native_sdk_mod.addImport("canvas", canvas_mod);
    return native_sdk_mod;
}

fn sqliteMigrationsSource(b: *std.Build, native_sdk_path: []const u8) std.Build.LazyPath {
    const generate = b.addSystemCommand(&.{"node"});
    generate.addFileArg(nativeSdkPath(b, native_sdk_path, "build/ts_run.mjs"));
    generate.addFileArg(nativeSdkPath(b, native_sdk_path, "packages/core/src/sqlite_cli.ts"));
    generate.addArg("--src");
    generate.addDirectoryArg(b.path("src"));
    generate.addArg("--zig-out");
    const migrations = generate.addOutputFileArg("migrations.zig");
    generate.addArgs(&.{ "--state", "src/schema/migrations.lock.json" });
    if (b.build_root.handle.access(b.graph.io, "src/schema/migrations.lock.json", .{})) |_| {
        generate.addFileInput(b.path("src/schema/migrations.lock.json"));
    } else |_| {}
    generate.addFileInput(nativeSdkPath(b, native_sdk_path, "packages/core/src/sqlite_codegen.ts"));
    generate.addFileInput(nativeSdkPath(b, native_sdk_path, "packages/core/src/sqlite_runtime_policy.ts"));
    addAppSqlDirInputs(b, generate, "src");
    return migrations;
}

fn addAppSqlDirInputs(b: *std.Build, run: *std.Build.Step.Run, src_path: []const u8) void {
    var dir = b.build_root.handle.openDir(b.graph.io, src_path, .{ .iterate = true }) catch return;
    defer dir.close(b.graph.io);
    var walker = dir.walk(b.allocator) catch return;
    defer walker.deinit();
    while (walker.next(b.graph.io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".sql")) continue;
        run.addFileInput(b.path(b.fmt("{s}/{s}", .{ src_path, entry.path })));
    }
}

fn addSqliteEngine(b: *std.Build, app_mod: *std.Build.Module, native_sdk_path: []const u8) void {
    app_mod.addIncludePath(nativeSdkPath(b, native_sdk_path, "third_party/sqlite"));
    app_mod.addCSourceFile(.{
        .file = nativeSdkPath(b, native_sdk_path, "third_party/sqlite/sqlite3.c"),
        .flags = &.{ "-DSQLITE_THREADSAFE=2", "-DSQLITE_OMIT_LOAD_EXTENSION", "-DSQLITE_DQS=0", "-DSQLITE_ENABLE_FTS5", "-DSQLITE_ENABLE_JSON1", "-DSQLITE_ENABLE_UPDATE_HOOK", "-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1", "-DSQLITE_DEFAULT_MEMSTATUS=0" },
    });
    app_mod.link_libc = true;
}

fn externalModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, native_sdk_path: []const u8, path: []const u8) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = nativeSdkPath(b, native_sdk_path, path),
        .target = target,
        .optimize = optimize,
    });
}

fn linkPlatform(b: *std.Build, target: std.Build.ResolvedTarget, app_mod: *std.Build.Module, exe: *std.Build.Step.Compile, platform: PlatformOption, web_engine: WebEngineOption, web_layer: bool, native_sdk_path: []const u8, cef_dir: []const u8, cef_auto_install: bool) void {
    if (platform == .macos) {
        const objc_sdk_include = if (b.sysroot) |sysroot| b.fmt("-I{s}/usr/include", .{sysroot}) else "";
        const deployment_flag = macosDeploymentFlag(b, target);
        const objc_flags: []const []const u8 = if (b.sysroot) |sysroot| &.{ "-fobjc-arc", "-fno-sanitize=builtin", "-ObjC", deployment_flag, "-isysroot", sysroot, objc_sdk_include } else &.{ "-fobjc-arc", "-fno-sanitize=builtin", "-ObjC", deployment_flag };
        app_mod.addCSourceFile(.{ .file = nativeSdkPath(b, native_sdk_path, "src/platform/macos/update/controller.m"), .flags = objc_flags });
        switch (web_engine) {
            .system => {
                app_mod.addCSourceFile(.{ .file = nativeSdkPath(b, native_sdk_path, "src/platform/macos/appkit_host.m"), .flags = objc_flags });
                app_mod.linkFramework("WebKit", .{});
            },
            .chromium => {
                const cef_check = addCefCheck(b, target, cef_dir);
                if (cef_auto_install) {
                    const cef_auto = b.addSystemCommand(&.{ "native", "cef", "install", "--dir", cef_dir });
                    cef_check.step.dependOn(&cef_auto.step);
                }
                exe.step.dependOn(&cef_check.step);
                const include_arg = b.fmt("-I{s}", .{cef_dir});
                const define_arg = b.fmt("-DNATIVE_SDK_CEF_DIR=\"{s}\"", .{cef_dir});
                // The SDK's usr/include must stay a system include dir (searched after zig's
                // bundled libc++/libc headers). A plain -I shadows libc++'s <string.h>/<math.h>
                // wrappers in ObjC++ and surfaces SDK nullability gaps as a diagnostic flood.
                const sdk_include = if (b.sysroot) |sysroot| b.fmt("-isystem{s}/usr/include", .{sysroot}) else "";
                const flags: []const []const u8 = if (b.sysroot) |sysroot| &.{ "-fobjc-arc", "-fno-sanitize=builtin", "-ObjC++", "-std=c++17", "-stdlib=libc++", deployment_flag, "-isysroot", sysroot, sdk_include, include_arg, define_arg } else &.{ "-fobjc-arc", "-fno-sanitize=builtin", "-ObjC++", "-std=c++17", "-stdlib=libc++", deployment_flag, include_arg, define_arg };
                app_mod.addCSourceFile(.{ .file = nativeSdkPath(b, native_sdk_path, "src/platform/macos/cef_host.mm"), .flags = flags });
                app_mod.addObjectFile(b.path(b.fmt("{s}/libcef_dll_wrapper/libcef_dll_wrapper.a", .{cef_dir})));
                app_mod.addFrameworkPath(b.path(b.fmt("{s}/Release", .{cef_dir})));
                app_mod.linkFramework("Chromium Embedded Framework", .{});
                app_mod.addRPath(.{ .cwd_relative = "@executable_path/Frameworks" });
            },
        }
        if (b.sysroot) |sysroot| {
            app_mod.addFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sysroot, "System/Library/Frameworks" }) });
        }
        app_mod.linkFramework("AppKit", .{});
        app_mod.linkFramework("AVFoundation", .{});
        app_mod.linkFramework("CoreMedia", .{});
        app_mod.linkFramework("ScreenCaptureKit", .{ .weak = true });
        app_mod.linkFramework("CoreVideo", .{});
        app_mod.linkFramework("MediaToolbox", .{});
        app_mod.linkFramework("Accelerate", .{});
        app_mod.linkFramework("Foundation", .{});
        app_mod.linkFramework("CoreText", .{});
        app_mod.linkFramework("UniformTypeIdentifiers", .{});
        app_mod.linkFramework("Security", .{});
        app_mod.linkFramework("Metal", .{});
        app_mod.linkFramework("QuartzCore", .{});
        app_mod.linkSystemLibrary("c", .{});
        if (web_engine == .chromium) app_mod.linkSystemLibrary("c++", .{});
    } else if (platform == .linux) {
        switch (web_engine) {
            .system => if (web_layer) {
                app_mod.addCSourceFile(.{ .file = nativeSdkPath(b, native_sdk_path, "src/platform/linux/gtk_host.c"), .flags = &.{} });
                app_mod.linkSystemLibrary("gtk4", .{});
                app_mod.linkSystemLibrary("webkitgtk-6.0", .{});
                app_mod.linkSystemLibrary("dl", .{});
            } else {
                // Native-only app (nothing in app.zon declares web use):
                // compile the GTK host without the embedded web layer.
                // The stub define excludes the layer outright — the host
                // honors it before probing for the WebKitGTK header, so
                // the layer stays out even on machines where the
                // development package is installed — libwebkitgtk is
                // neither linked nor required at runtime, and the
                // executable carries no WebKit reference at all. This
                // is the expected, configured state of every canvas
                // app on Linux, so the stub compile is deliberately
                // silent — no build note, no compiler diagnostic (the
                // host's seam comment explains why even an
                // informational pragma is dangerous); a stubbed host
                // teaches at runtime by reporting WebViewNotFound the
                // moment an app actually uses a WebView.
                app_mod.addCSourceFile(.{ .file = nativeSdkPath(b, native_sdk_path, "src/platform/linux/gtk_host.c"), .flags = &.{"-DNATIVE_SDK_ALLOW_WEBKITGTK_STUB"} });
                app_mod.linkSystemLibrary("gtk4", .{});
                app_mod.linkSystemLibrary("dl", .{});
            },
            .chromium => {
                const cef_check = addCefCheck(b, target, cef_dir);
                if (cef_auto_install) {
                    const cef_auto = b.addSystemCommand(&.{ "native", "cef", "install", "--dir", cef_dir });
                    cef_check.step.dependOn(&cef_auto.step);
                }
                exe.step.dependOn(&cef_check.step);
                const include_arg = b.fmt("-I{s}", .{cef_dir});
                const define_arg = b.fmt("-DNATIVE_SDK_CEF_DIR=\"{s}\"", .{cef_dir});
                app_mod.addCSourceFile(.{ .file = nativeSdkPath(b, native_sdk_path, "src/platform/linux/cef_host.cpp"), .flags = &.{ "-std=c++17", include_arg, define_arg } });
                app_mod.addObjectFile(b.path(b.fmt("{s}/libcef_dll_wrapper/libcef_dll_wrapper.a", .{cef_dir})));
                app_mod.addLibraryPath(b.path(b.fmt("{s}/Release", .{cef_dir})));
                app_mod.linkSystemLibrary("cef", .{});
                app_mod.addRPath(.{ .cwd_relative = "$ORIGIN" });
            },
        }
        app_mod.linkSystemLibrary("c", .{});
        if (web_engine == .chromium) app_mod.linkSystemLibrary("stdc++", .{});
    } else if (platform == .windows) {
        // Common-controls v6 and per-monitor-v2 DPI awareness, as the
        // Native SDK build graph declares them: without the manifest
        // Windows bitmap-stretches the window (WebView included) on
        // scaled displays and binds the classic v5 controls.
        exe.win32_manifest = nativeSdkPath(b, native_sdk_path, "assets/native-sdk.manifest");
        switch (web_engine) {
            .system => if (web_layer) {
                // The vendored WebView2 SDK header (third_party/webview2)
                // turns on the host's embedded-WebView layer; the host
                // fails the compile by design if it cannot be found.
                app_mod.addIncludePath(nativeSdkPath(b, native_sdk_path, "third_party/webview2/include"));
                if (windowsSdkWinrtIncludeDir(b, target)) |winrt| app_mod.addSystemIncludePath(.{ .cwd_relative = winrt });
                app_mod.addCSourceFile(.{ .file = nativeSdkPath(b, native_sdk_path, "src/platform/windows/webview2_host.cpp"), .flags = windowsHostCxxFlags(b, native_sdk_path, target, &.{}) });
                // WebView2Loader.dll rides next to the installed app
                // executable: the host loads it at runtime to discover
                // the machine's WebView2 runtime. Canvas apps never
                // touch it.
                const loader = b.addInstallBinFile(nativeSdkPath(b, native_sdk_path, webView2LoaderSubPath(target)), "WebView2Loader.dll");
                b.getInstallStep().dependOn(&loader.step);
            } else {
                // Native-only app (nothing in app.zon declares web use):
                // compile the host without the embedded-WebView layer.
                // The stub define excludes the layer outright — the host
                // honors it before probing for the WebView2 header, so
                // the layer stays out even on machines where the SDK
                // headers are reachable through the system include paths
                // — no WebView2Loader.dll is installed or path-wired,
                // and the executable carries no reference to it at all.
                // This is the expected, configured state of every
                // canvas app on Windows, so the stub compile is
                // deliberately silent — no build note, no compiler
                // diagnostic (the host's seam comment explains why
                // even an informational pragma is dangerous); a
                // stubbed host teaches at runtime by reporting
                // WebViewNotFound the moment an app actually uses a
                // WebView.
                app_mod.addCSourceFile(.{ .file = nativeSdkPath(b, native_sdk_path, "src/platform/windows/webview2_host.cpp"), .flags = windowsHostCxxFlags(b, native_sdk_path, target, &.{"-DNATIVE_SDK_ALLOW_WEBVIEW2_STUB"}) });
            },
            .chromium => {
                const cef_check = addCefCheck(b, target, cef_dir);
                if (cef_auto_install) {
                    const cef_auto = b.addSystemCommand(&.{ "native", "cef", "install", "--dir", cef_dir });
                    cef_check.step.dependOn(&cef_auto.step);
                }
                exe.step.dependOn(&cef_check.step);
                const include_arg = b.fmt("-I{s}", .{cef_dir});
                const define_arg = b.fmt("-DNATIVE_SDK_CEF_DIR=\"{s}\"", .{cef_dir});
                app_mod.addCSourceFile(.{ .file = nativeSdkPath(b, native_sdk_path, "src/platform/windows/cef_host.cpp"), .flags = windowsHostCxxFlags(b, native_sdk_path, target, &.{ include_arg, define_arg }) });
                app_mod.addObjectFile(b.path(b.fmt("{s}/libcef_dll_wrapper/libcef_dll_wrapper.lib", .{cef_dir})));
                app_mod.addLibraryPath(b.path(b.fmt("{s}/Release", .{cef_dir})));
            },
        }
        app_mod.addCSourceFile(.{ .file = nativeSdkPath(b, native_sdk_path, "src/platform/windows/gpu_surface_renderer.cpp"), .flags = windowsHostCxxFlags(b, native_sdk_path, target, &.{}) });
        app_mod.linkSystemLibrary("c", .{});
        // The MSVC target compiles the hosts against the toolchain's own
        // STL, which pulls in msvcprt/vcruntime through its default-lib
        // directives; Zig's libc++/libc++abi cannot be built against the
        // MSVC CRT headers (cxxabi.h collides with vcruntime_typeinfo.h).
        if (target.result.abi != .msvc) app_mod.linkSystemLibrary("c++", .{});
        app_mod.linkSystemLibrary("user32", .{});
        app_mod.linkSystemLibrary("gdi32", .{});
        app_mod.linkSystemLibrary("d2d1", .{});
        app_mod.linkSystemLibrary("dwrite", .{});
        app_mod.linkSystemLibrary("imm32", .{});
        app_mod.linkSystemLibrary("comctl32", .{});
        app_mod.linkSystemLibrary("ole32", .{});
        app_mod.linkSystemLibrary("oleacc", .{});
        app_mod.linkSystemLibrary("shell32", .{});
        // TypeScript cores link ScriptC's host runtime, whose network-interface
        // helpers use GetAdaptersAddresses and Winsock address conversion.
        app_mod.linkSystemLibrary("iphlpapi", .{});
        app_mod.linkSystemLibrary("ws2_32", .{});
        // The audio backend: Media Foundation (session + source resolver
        // + streaming audio renderer) and WinHTTP (the cache fill).
        app_mod.linkSystemLibrary("mf", .{});
        app_mod.linkSystemLibrary("mfplat", .{});
        app_mod.linkSystemLibrary("winhttp", .{});
        if (web_engine == .chromium) app_mod.linkSystemLibrary("libcef", .{});
    }
}

/// The vendored WebView2Loader.dll for the target architecture, relative
/// to the framework root.
fn webView2LoaderSubPath(target: std.Build.ResolvedTarget) []const u8 {
    return if (target.result.cpu.arch == .aarch64)
        "third_party/webview2/arm64/WebView2Loader.dll"
    else
        "third_party/webview2/x64/WebView2Loader.dll";
}

/// The Windows SDK's `Include/<version>/winrt` directory for an MSVC target,
/// or null for any other target or when no Windows 10/11 SDK is installed.
/// The WebView2 host's COM plumbing (WRL's ComPtr and Callback) lives there:
/// Zig's MSVC libc discovery adds only the SDK's ucrt/um/shared directories,
/// while the GNU targets get WRL from Zig's bundled mingw-w64 headers. A
/// miss leaves the path alone and the host's `wrl.h not found` error names
/// the gap.
fn windowsSdkWinrtIncludeDir(b: *std.Build, target: std.Build.ResolvedTarget) ?[]const u8 {
    if (comptime @import("builtin").os.tag != .windows) return null;
    if (target.result.os.tag != .windows or target.result.abi != .msvc) return null;
    const sdk = std.zig.WindowsSdk.find(b.allocator, b.graph.io, target.result.cpu.arch, &b.graph.environ_map) catch return null;
    const installation = sdk.windows10sdk orelse return null;
    return b.pathJoin(&.{ installation.path, "Include", installation.version, "winrt" });
}

/// `zig build run` and `zig build dev` execute the cached artifact, which
/// has no installed WebView2Loader.dll beside it; the vendored loader's
/// directory goes on the step's PATH so the host's LoadLibrary resolves it
/// (`native dev` passes its environment on to the app it spawns). A
/// native-only build never loads the library, so its PATH stays clean.
fn addWebView2RuntimeRunFiles(b: *std.Build, target: std.Build.ResolvedTarget, run: *std.Build.Step.Run, web_engine: WebEngineOption, web_layer: bool, native_sdk_path: []const u8) void {
    if (web_engine != .system) return;
    if (!web_layer) return;
    if (target.result.os.tag != .windows) return;
    const loader_dir = std.fs.path.dirname(webView2LoaderSubPath(target)).?;
    run.addPathDir(b.pathFromRoot(b.pathJoin(&.{ native_sdk_path, loader_dir })));
}

fn addCefRuntimeRunFiles(b: *std.Build, target: std.Build.ResolvedTarget, run: *std.Build.Step.Run, exe: *std.Build.Step.Compile, web_engine: WebEngineOption, cef_dir: []const u8) void {
    if (web_engine != .chromium) return;
    if (target.result.os.tag != .macos) return;
    const copy = b.addSystemCommand(&.{
        "sh", "-c",
        b.fmt(
            \\set -e
            \\exe="$0"
            \\exe_dir="$(dirname "$exe")"
            \\rm -rf "zig-out/Frameworks/Chromium Embedded Framework.framework" "zig-out/bin/Frameworks/Chromium Embedded Framework.framework" ".zig-cache/o/Frameworks/Chromium Embedded Framework.framework" &&
            \\mkdir -p "zig-out/Frameworks" "zig-out/bin/Frameworks" ".zig-cache/o/Frameworks" "$exe_dir" &&
            \\cp -R "{s}/Release/Chromium Embedded Framework.framework" "zig-out/Frameworks/" &&
            \\cp -R "{s}/Release/Chromium Embedded Framework.framework" "zig-out/bin/Frameworks/" &&
            \\cp -R "{s}/Release/Chromium Embedded Framework.framework" ".zig-cache/o/Frameworks/" &&
            \\cp "{s}/Release/Chromium Embedded Framework.framework/Libraries/libEGL.dylib" "$exe_dir/" &&
            \\cp "{s}/Release/Chromium Embedded Framework.framework/Libraries/libGLESv2.dylib" "$exe_dir/" &&
            \\cp "{s}/Release/Chromium Embedded Framework.framework/Libraries/libvk_swiftshader.dylib" "$exe_dir/" &&
            \\cp "{s}/Release/Chromium Embedded Framework.framework/Libraries/vk_swiftshader_icd.json" "$exe_dir/"
        , .{ cef_dir, cef_dir, cef_dir, cef_dir, cef_dir, cef_dir, cef_dir }),
    });
    copy.addFileArg(exe.getEmittedBin());
    run.step.dependOn(&copy.step);
}

fn addCefCheck(b: *std.Build, target: std.Build.ResolvedTarget, cef_dir: []const u8) *std.Build.Step.Run {
    const script = switch (target.result.os.tag) {
        .macos => b.fmt(
            \\test -f "{s}/include/cef_app.h" &&
            \\test -d "{s}/Release/Chromium Embedded Framework.framework" &&
            \\test -f "{s}/libcef_dll_wrapper/libcef_dll_wrapper.a" || {{
            \\  echo "missing CEF dependency for -Dweb-engine=chromium" >&2
            \\  echo "Expected:" >&2
            \\  echo "  {s}/include/cef_app.h" >&2
            \\  echo "  {s}/Release/Chromium Embedded Framework.framework" >&2
            \\  echo "  {s}/libcef_dll_wrapper/libcef_dll_wrapper.a" >&2
            \\  echo "Fix with: native cef install --dir {s}" >&2
            \\  echo "Or rerun with: -Dcef-auto-install=true" >&2
            \\  echo "Pass -Dcef-dir=/path/to/cef if your bundle lives elsewhere." >&2
            \\  exit 1
            \\}}
        , .{ cef_dir, cef_dir, cef_dir, cef_dir, cef_dir, cef_dir, cef_dir }),
        .linux => b.fmt(
            \\test -f "{s}/include/cef_app.h" &&
            \\test -f "{s}/Release/libcef.so" &&
            \\test -f "{s}/libcef_dll_wrapper/libcef_dll_wrapper.a" || {{
            \\  echo "missing CEF dependency for -Dweb-engine=chromium" >&2
            \\  echo "Fix with: native cef install --dir {s}" >&2
            \\  exit 1
            \\}}
        , .{ cef_dir, cef_dir, cef_dir, cef_dir }),
        .windows => b.fmt(
            \\test -f "{s}/include/cef_app.h" &&
            \\test -f "{s}/Release/libcef.dll" &&
            \\test -f "{s}/libcef_dll_wrapper/libcef_dll_wrapper.lib" || {{
            \\  echo "missing CEF dependency for -Dweb-engine=chromium" >&2
            \\  echo "Fix with: native cef install --dir {s}" >&2
            \\  exit 1
            \\}}
        , .{ cef_dir, cef_dir, cef_dir, cef_dir }),
        else => "echo unsupported CEF target >&2; exit 1",
    };
    return b.addSystemCommand(&.{ "sh", "-c", script });
}

fn packageSuffix(target: PackageTarget) []const u8 {
    return switch (target) {
        .macos => ".app",
        .windows, .linux => "",
    };
}

/// What this build graph reads out of app.zon: the web-engine/CEF
/// knobs and the web-layer inference inputs. An unreadable or
/// unparsable manifest falls back to the system engine WITH the web
/// layer kept — over-inclusion is a size cost, wrong exclusion is a
/// broken app.
const AppManifestBuildConfig = struct {
    name: []const u8 = "app",
    frontend_dist: []const u8 = "dist",
    minimum_os_version: MinimumOsVersion = .{},
    web_engine: WebEngineOption = .system,
    cef_dir: []const u8 = "third_party/cef/macos",
    cef_auto_install: bool = false,
    webview_layer: WebLayerOption = .auto,
    dock_visible: bool = true,
    privacy: MacosPrivacy = .{},
    sqlite_capability: bool = false,
    relational_capability: bool = false,
    updates_enabled: bool = false,
    /// The first web declaration found (for teaching messages), or
    /// null when app.zon declares no web use. `web_engine = "system"`
    /// alone is NOT web intent — it is the default in many canvas
    /// manifests.
    web_declaration: ?[]const u8 = null,
    /// What the Windows exe carries in its version information and
    /// icon (see addWindowsResources).
    display_name: []const u8 = "This app",
    version: []const u8 = "0.0.0",
    publisher: ?[]const u8 = null,
    icons: []const []const u8 = &.{},
};

/// The lenient app.zon shape parsed for inference: only the fields
/// that decide the web layer and the web engine; everything else is
/// ignored. Full schema validation stays with `native validate`.
const InferenceManifest = struct {
    name: []const u8 = "This app",
    display_name: ?[]const u8 = null,
    version: []const u8 = "0.0.0",
    publisher: ?[]const u8 = null,
    icons: []const []const u8 = &.{},
    webview: struct {
        permissions: struct {
            camera: []const u8 = "ask",
            microphone: []const u8 = "ask",
        } = .{},
    } = .{},
    capabilities: []const []const u8 = &.{},
    permissions: []const []const u8 = &.{},
    dock_visible: bool = true,
    minimum_os_version: MinimumOsVersion = .{},
    web_engine: []const u8 = "system",
    webview_layer: []const u8 = "auto",
    cef: struct {
        dir: []const u8 = "third_party/cef/macos",
        auto_install: bool = false,
    } = .{},
    frontend: ?struct { dist: []const u8 = "dist" } = null,
    updates: ?struct {} = null,
    shell: struct {
        windows: []const struct {
            views: []const struct {
                kind: []const u8 = "",
            } = &.{},
        } = &.{},
    } = .{},
};

fn defaultCefDir(platform: PlatformOption, configured: []const u8) []const u8 {
    if (!std.mem.eql(u8, configured, "third_party/cef/macos")) return configured;
    return switch (platform) {
        .linux => "third_party/cef/linux",
        .windows => "third_party/cef/windows",
        else => configured,
    };
}

fn appManifestBuildConfig(b: *std.Build) AppManifestBuildConfig {
    // The fallback for a manifest this lenient parse cannot read
    // keeps the web layer (see AppManifestBuildConfig): a shape
    // mismatch here is not proof the app declares no web use.
    const fallback: AppManifestBuildConfig = .{ .web_declaration = "an app.zon this build graph could not parse" };
    const source = @embedFile("app.zon");
    @setEvalBranchQuota(4000);
    const raw = std.zon.parse.fromSliceAlloc(InferenceManifest, b.allocator, source, null, .{ .ignore_unknown_fields = true }) catch return fallback;
    var config: AppManifestBuildConfig = .{
        .name = raw.name,
        .frontend_dist = if (raw.frontend) |frontend| frontend.dist else "dist",
        .minimum_os_version = raw.minimum_os_version,
        .web_engine = parseWebEngine(raw.web_engine) orelse .system,
        .cef_dir = raw.cef.dir,
        .cef_auto_install = raw.cef.auto_install,
        .webview_layer = parseWebLayer(raw.webview_layer) orelse @panic("app.zon .webview_layer must be \"auto\", \"include\", or \"exclude\""),
        .dock_visible = raw.dock_visible,
        .privacy = .{
            .display_name = raw.display_name orelse raw.name,
            .web_camera = !std.mem.eql(u8, raw.webview.permissions.camera, "deny"),
            .web_microphone = !std.mem.eql(u8, raw.webview.permissions.microphone, "deny"),
            .microphone = hasManifestPermission(raw.permissions, "microphone"),
            .system_audio = hasManifestPermission(raw.permissions, "system_audio"),
        },
        .sqlite_capability = hasManifestCapability(raw.capabilities, "store") or hasManifestCapability(raw.capabilities, "sqlite"),
        .relational_capability = hasManifestCapability(raw.capabilities, "sqlite"),
        .updates_enabled = raw.updates != null,
        .display_name = raw.display_name orelse raw.name,
        .version = raw.version,
        .publisher = raw.publisher,
        .icons = raw.icons,
    };
    config.web_declaration = blk: {
        if (raw.frontend != null) break :blk "a .frontend block";
        for (raw.capabilities) |capability| {
            if (std.mem.eql(u8, capability, "webview")) break :blk "the \"webview\" capability";
        }
        for (raw.shell.windows) |window| {
            for (window.views) |view| {
                if (std.mem.eql(u8, view.kind, "webview")) break :blk "a .shell webview view";
            }
        }
        break :blk null;
    };
    return config;
}

fn appManifestModule(b: *std.Build) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path("app.zon") });
}

fn hasManifestPermission(permissions: []const []const u8, name: []const u8) bool {
    for (permissions) |permission| {
        if (std.mem.eql(u8, permission, name)) return true;
    }
    return false;
}

fn hasManifestCapability(capabilities: []const []const u8, name: []const u8) bool {
    for (capabilities) |capability| {
        if (std.mem.eql(u8, capability, name)) return true;
    }
    return false;
}

/// The web-layer decision for this build — the same declare-to-use
/// contract the Native SDK's standard build graph, CLI, and runner
/// apply: an app is WEB when app.zon declares web use (a .frontend
/// block, the "webview" capability, a .shell webview view) or the
/// build resolves to the Chromium engine; otherwise it is
/// NATIVE-ONLY and the platform host compiles without the
/// embedded-WebView layer. `.webview_layer` (and `-Dweb-layer`)
/// override the inference — but an exclude that contradicts a web
/// declaration is a hard configure error, never a silently broken
/// app.
fn resolveWebLayer(config: AppManifestBuildConfig, web_engine: WebEngineOption, override: ?WebLayerOption) bool {
    const setting = override orelse config.webview_layer;
    const declaration: ?[]const u8 = config.web_declaration orelse
        (if (web_engine == .chromium) "the Chromium web engine" else null);
    return switch (setting) {
        .include => true,
        .auto => declaration != null,
        .exclude => {
            if (declaration) |reason| {
                std.debug.panic(
                    "the web layer is excluded ({s}) but the app declares web use ({s}); remove the exclude or drop the web declaration",
                    .{ if (override != null) "-Dweb-layer=exclude" else "app.zon .webview_layer = \"exclude\"", reason },
                );
            }
            return false;
        },
    };
}

fn parseWebEngine(value: []const u8) ?WebEngineOption {
    if (std.mem.eql(u8, value, "system")) return .system;
    if (std.mem.eql(u8, value, "chromium")) return .chromium;
    return null;
}

fn parseWebLayer(value: []const u8) ?WebLayerOption {
    if (std.mem.eql(u8, value, "auto")) return .auto;
    if (std.mem.eql(u8, value, "include")) return .include;
    if (std.mem.eql(u8, value, "exclude")) return .exclude;
    return null;
}
