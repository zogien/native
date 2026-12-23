const std = @import("std");
const web_engine = @import("web_engine.zig");

pub const RawManifest = struct {
    /// Editor-only JSON Schema association. The manifest tooling ignores the
    /// value after parsing; app.json scaffolds point it at the published SDK
    /// schema so editors can complete and validate the full manifest surface.
    @"$schema": ?[]const u8 = null,
    id: []const u8,
    name: []const u8,
    display_name: ?[]const u8 = null,
    description: ?[]const u8 = null,
    /// Who publishes the app: the Windows uninstall entry's Publisher and
    /// the CompanyName of the Windows installer and app executable.
    publisher: ?[]const u8 = null,
    version: []const u8,
    icons: []const []const u8 = &.{},
    info_plist: struct { macos: ?[]const u8 = null } = .{},
    minimum_os_version: @import("macos_version.zig").Settings = .{},
    platforms: ?[]const []const u8 = null,
    permissions: []const []const u8 = &.{},
    capabilities: []const []const u8 = &.{},
    /// Whether the app launches with a Dock/app-switcher presence on
    /// macOS. False selects the accessory activation policy before any
    /// startup window is created; the runtime dock-presence command may
    /// still promote or demote the app later.
    dock_visible: bool = true,
    /// Whether one process per data directory (per login session on Windows)
    /// owns the app (the default data directory by bundle id, any other
    /// override by its root). A later launch hands its working directory and arguments
    /// to the owner over the `native-sdk.app.launches` channel source and
    /// exits before creating windows.
    single_instance: bool = false,
    persist: ?RawPersist = null,
    images: RawImages = .{},
    service_packages: []const RawServicePackage = &.{},
    /// Which carrier runs src/services operations: "auto" (the default child
    /// carrier), "in_process", or "child".
    service_carrier: []const u8 = "auto",
    /// In-process service pool width (1-16); 0 keeps the runtime default
    /// (min(4, cores)).
    service_pool_size: u8 = 0,
    bridge: RawBridge = .{},
    web_engine: []const u8 = @tagName(web_engine.default_engine),
    webview_layer: []const u8 = "auto",
    /// How a TypeScript core compiles: "external" (the default and only
    /// lane — the external core compiler). The removed transpiled
    /// lane's spelling is refused with a teaching at validation.
    core_compiler: []const u8 = "external",
    theme: ?[]const u8 = null,
    theme_accent: ?[]const u8 = null,
    cef: RawCef = .{},
    frontend: ?RawFrontend = null,
    security: RawSecurity = .{},
    assets: RawAssets = .{},
    windows: []const RawWindow = &.{},
    shell: RawShell = .{},
    commands: []const RawCommand = &.{},
    menus: []const RawMenu = &.{},
    shortcuts: []const RawShortcut = &.{},
    file_associations: []const RawFileAssociation = &.{},
    url_schemes: []const RawUrlScheme = &.{},
    updates: RawUpdates = .{},
    external_bin: []const ExternalBin = &.{},
    resources: []const Resource = &.{},
    dmg: RawDmg = .{},
    installer: RawInstaller = .{},
    signing: RawSigning = .{},
    webview: RawWebView = .{},
};

/// ZON's typed decoder also accepts a byte-array literal for a []const u8
/// and null for an optional. A supplied plist path must be a string literal.
pub fn parseZon(arena: std.mem.Allocator, source: [:0]const u8) !RawManifest {
    var diag: std.zon.parse.Diagnostics = .{};
    defer diag.deinit(arena);
    @setEvalBranchQuota(4000);
    const raw = try std.zon.parse.fromSliceAlloc(RawManifest, arena, source, &diag, .{});
    if (zonField(diag.zoir, .root, "info_plist")) |plist| {
        if (zonField(diag.zoir, plist, "macos")) |path| {
            if (path.get(diag.zoir) != .string_literal) return error.InvalidInfoPlistType;
        }
    }
    return raw;
}

fn zonField(zoir: std.zig.Zoir, parent: std.zig.Zoir.Node.Index, field: []const u8) ?std.zig.Zoir.Node.Index {
    const node = parent.get(zoir);
    if (node != .struct_literal) return null;
    for (node.struct_literal.names, 0..) |name, i| {
        if (std.mem.eql(u8, name.get(zoir), field)) return node.struct_literal.vals.at(@intCast(i));
    }
    return null;
}

/// Which browser behaviors an app's WebViews keep. The defaults are
/// WebView2's own, except page zoom and swipe navigation, which stay off,
/// and downloads and permission requests, which ask the user.
pub const RawWebView = struct {
    /// WebView2's browser keys (F5, Ctrl+R, Ctrl+P, Ctrl+F, Alt+Left, ...).
    /// Windows only.
    browser_shortcuts: bool = true,
    /// The right-click menu: "browser", "edit" or "none". Windows only.
    context_menu: []const u8 = "browser",
    /// Page zoom from the keyboard, Ctrl+wheel and pinch.
    zoom: bool = false,
    /// Back and forward by a horizontal touchpad or touch swipe.
    swipe_navigation: bool = false,
    /// What a download a page starts does: "ask" (a save dialog),
    /// "downloads_folder" (saved to Downloads without asking) or "deny".
    downloads: []const u8 = "ask",
    /// How a page's permission requests are answered, per kind.
    permissions: RawWebViewPermissions = .{},
};

/// One answer per permission a page can request: "ask" (the user
/// decides), "allow" or "deny".
pub const RawWebViewPermissions = struct {
    camera: []const u8 = "ask",
    microphone: []const u8 = "ask",
    geolocation: []const u8 = "ask",
    notifications: []const u8 = "ask",
    clipboard_read: []const u8 = "ask",
};

/// How packaging signs each platform's executables.
pub const RawSigning = struct {
    windows: RawWindowsSigning = .{},
};

pub const RawWindowsSigning = struct {
    /// A command line with %1 for the file. Packaging runs it on the app's
    /// executables before it builds any package, then on the launcher, the
    /// installer and the uninstaller.
    command: ?[]const u8 = null,
};

pub const ExternalBin = struct {
    platforms: ?[]const []const u8 = null,
    path: []const u8,
    name: ?[]const u8 = null,
    entitlements: ?[]const u8 = null,

    pub fn destination(self: ExternalBin) []const u8 {
        return self.name orelse @import("std").fs.path.basenamePosix(self.path);
    }
};

pub const Resource = struct {
    platforms: ?[]const []const u8 = null,
    path: []const u8,
    target: []const u8,
};

pub const RawUpdates = struct {
    feed_url: ?[]const u8 = null,
    public_key: ?[]const u8 = null,
    public_keys: []const []const u8 = &.{},
    channels: ?[]const []const u8 = null,
    check_on_start: bool = false,
    mode: ?[]const u8 = null,
};

pub const RawImages = struct {
    max_image_pixel_bytes: usize = 1024 * 1024,
};

pub const RawServicePackage = struct {
    name: []const u8,
    version: []const u8,
    content_hash: []const u8,
};

pub const RawPersist = struct {
    version: u64,
    debounce_ms: u32 = 500,
    restore: RawPersistRestore,
};

pub const RawPersistRestore = struct {
    ok: []const u8,
    none: []const u8,
    err: []const u8,
};

pub const RawCef = struct {
    dir: []const u8 = web_engine.default_cef_dir,
    auto_install: bool = false,
};

pub const RawBridge = struct {
    commands: []const RawBridgeCommand = &.{},
};

pub const RawBridgeCommand = struct {
    name: []const u8,
    permissions: []const []const u8 = &.{},
    origins: []const []const u8 = &.{},
};

pub const RawFrontend = struct {
    dist: []const u8 = "dist",
    entry: []const u8 = "index.html",
    spa_fallback: bool = true,
    dev: ?RawFrontendDev = null,
};

pub const RawFrontendDev = struct {
    url: []const u8,
    command: []const []const u8 = &.{},
    ready_path: []const u8 = "/",
    timeout_ms: u32 = 30_000,
};

pub const RawWebViewPermissionOverrides = struct {
    camera: ?[]const u8 = null,
    microphone: ?[]const u8 = null,
    geolocation: ?[]const u8 = null,
    notifications: ?[]const u8 = null,
    clipboard_read: ?[]const u8 = null,
};

pub const RawWebViewSecurity = struct {
    label: []const u8 = "",
    allowed_origins: []const []const u8 = &.{},
    permissions: RawWebViewPermissionOverrides = .{},
};

pub const RawSecurity = struct {
    webviews: []const RawWebViewSecurity = &.{},
    navigation: RawNavigation = .{},
};

/// Launch-registered assets (the TypeScript-core wiring's image channel):
/// each image is read once at launch and registered on the installing
/// frame under its declared `ImageId` — the id markup avatar bindings
/// reference.
pub const RawAssets = struct {
    images: []const RawImageAsset = &.{},
    fonts: []const RawFontAsset = &.{},
};

pub const RawFontAsset = struct {
    id: u64,
    path: []const u8,
};

pub const RawImageAsset = struct {
    id: u64,
    path: []const u8,
};

pub const RawNavigation = struct {
    allowed_origins: []const []const u8 = &.{},
    external_links: RawExternalLinks = .{},
};

pub const RawExternalLinks = struct {
    action: []const u8 = "deny",
    allowed_urls: []const []const u8 = &.{},
};

pub const RawWindow = struct {
    window_drag_regions: bool = false,
    label: []const u8 = "main",
    title: ?[]const u8 = null,
    width: f32 = 720,
    height: f32 = 480,
    x: ?f32 = null,
    y: ?f32 = null,
    resizable: bool = true,
    restore_state: bool = true,
    titlebar: []const u8 = "standard",
    transparent: bool = false,
    always_on_top: bool = false,
    click_through: bool = false,
    activate_on_show: bool = true,
    initially_hidden: bool = false,
    allows_fullscreen: bool = true,
    min_width: f32 = 0,
    min_height: f32 = 0,
    close_policy: []const u8 = "quit",
};

pub const RawShell = struct {
    windows: []const RawShellWindow = &.{},
    chrome: RawShellChrome = .{},
};

pub const RawShellChrome = struct {
    tabs: []const RawShellTab = &.{},
    primary_action: ?RawShellPrimaryAction = null,
};

pub const RawShellTab = struct {
    id: []const u8,
    label: []const u8,
    icon: []const u8 = "",
};

pub const RawShellPrimaryAction = struct {
    id: []const u8,
    label: []const u8,
    icon: []const u8 = "",
};

pub const RawShellWindow = struct {
    window_drag_regions: bool = false,
    label: []const u8 = "main",
    title: ?[]const u8 = null,
    width: f32 = 720,
    height: f32 = 480,
    x: ?f32 = null,
    y: ?f32 = null,
    resizable: bool = true,
    restore_state: bool = true,
    restore_policy: []const u8 = "clamp_to_visible_screen",
    titlebar: []const u8 = "standard",
    transparent: bool = false,
    always_on_top: bool = false,
    click_through: bool = false,
    activate_on_show: bool = true,
    initially_hidden: bool = false,
    allows_fullscreen: bool = true,
    min_width: f32 = 0,
    min_height: f32 = 0,
    close_policy: []const u8 = "quit",
    views: []const RawShellView = &.{},
};

pub const RawShellView = struct {
    window_drag_regions: bool = false,
    label: []const u8,
    kind: []const u8,
    parent: ?[]const u8 = null,
    edge: ?[]const u8 = null,
    axis: ?[]const u8 = null,
    x: ?f32 = null,
    y: ?f32 = null,
    width: ?f32 = null,
    height: ?f32 = null,
    min_width: ?f32 = null,
    min_height: ?f32 = null,
    max_width: ?f32 = null,
    max_height: ?f32 = null,
    fill: bool = false,
    layer: i32 = 0,
    visible: bool = true,
    enabled: bool = true,
    role: ?[]const u8 = null,
    accessibility_label: ?[]const u8 = null,
    url: ?[]const u8 = null,
    text: ?[]const u8 = null,
    command: ?[]const u8 = null,
    gpu_backend: ?[]const u8 = null,
    gpu_pixel_format: ?[]const u8 = null,
    gpu_present_mode: ?[]const u8 = null,
    gpu_alpha_mode: ?[]const u8 = null,
    gpu_color_space: ?[]const u8 = null,
    gpu_vsync: ?bool = null,
};

pub const RawShortcut = struct {
    id: []const u8,
    key: []const u8,
    modifiers: []const []const u8 = &.{},
};

pub const RawCommand = struct {
    id: []const u8,
    title: []const u8 = "",
    enabled: bool = true,
    checked: bool = false,
};

pub const RawMenu = struct {
    title: []const u8,
    items: []const RawMenuItem = &.{},
};

pub const RawMenuItem = struct {
    label: []const u8 = "",
    command: []const u8 = "",
    key: []const u8 = "",
    modifiers: []const []const u8 = &.{},
    separator: bool = false,
    enabled: bool = true,
    checked: bool = false,
};

pub const RawFileAssociation = struct {
    name: []const u8,
    role: []const u8 = "viewer",
    extensions: []const []const u8 = &.{},
    mime_types: []const []const u8 = &.{},
    icon: ?[]const u8 = null,
};

pub const RawUrlScheme = struct {
    scheme: []const u8,
    role: []const u8 = "viewer",
};

pub const RawDmgPosition = struct {
    x: u16,
    y: u16,
};

/// One visible Finder item in an explicitly art-directed DMG. `app` names
/// the packaged bundle (and may override its DMG-only display name),
/// `applications` creates the conventional alias,
/// `file` copies a project-relative file or directory, and `link` creates a
/// symlink to an absolute path. An explicit list replaces the legacy fixed
/// app/Applications pair.
pub const RawDmgItem = struct {
    kind: []const u8,
    path: ?[]const u8 = null,
    name: ?[]const u8 = null,
    position: RawDmgPosition,
};

/// Finder presentation for the macOS archive produced by
/// `native package --target macos --archive`. The defaults are a complete
/// drag-to-Applications layout; apps only declare this block when they want
/// to art-direct it.
pub const RawDmg = struct {
    volume_name: ?[]const u8 = null,
    background: ?[]const u8 = null,
    window_width: u16 = 660,
    window_height: u16 = 400,
    icon_size: u16 = 128,
    app_position: RawDmgPosition = .{ .x = 166, .y = 182 },
    applications_position: RawDmgPosition = .{ .x = 486, .y = 182 },
    applications_link: bool = true,
    items: []const RawDmgItem = &.{},
};

/// The Windows installer `native package --installer` builds
/// (windows_nsis.zig). Every field is optional; the defaults are a
/// per-user wizard in English and Simplified Chinese with a directory
/// page, Start menu folder, desktop shortcut and run-after-finish
/// checkboxes, and a WebView2 runtime check for apps that ship the
/// WebView2 layer.
pub const RawInstaller = struct {
    /// "current_user" (the default), "per_machine" or "both".
    install_mode: ?[]const u8 = null,
    allow_change_directory: bool = true,
    /// A project-relative .txt or .rtf license shown before installing.
    license: ?[]const u8 = null,
    /// BCP 47 tags; the first is the fallback ("en-US", "zh-CN").
    languages: ?[]const []const u8 = null,
    desktop_shortcut: bool = true,
    run_after_finish: bool = true,
    /// A project-relative .nsh defining NATIVE_HOOK_PREINSTALL,
    /// NATIVE_HOOK_POSTINSTALL, NATIVE_HOOK_PREUNINSTALL or
    /// NATIVE_HOOK_POSTUNINSTALL macros.
    hooks: ?[]const u8 = null,
    /// "download_bootstrapper" (the default) or "skip".
    webview2: ?[]const u8 = null,
    webview2_min_version: ?[]const u8 = null,
    /// The earlier spelling of `signing.windows.command`, still accepted.
    sign_command: ?[]const u8 = null,
};

/// Each block lists exactly the fields in one manifest object. Check nested
/// objects too, so adding e.g. another navigation option demands a decision.
const Consumer = enum { shared, app_specific, tooling };

fn classify(comptime T: type, comptime groups: anytype) void {
    comptime {
        var count = 0;
        for (std.meta.fields(@TypeOf(groups))) |group| {
            _ = @field(Consumer, group.name);
            const names: []const u8 = @field(groups, group.name);
            var tokens = std.mem.tokenizeScalar(u8, names, ' ');
            while (tokens.next()) |name| {
                if (!@hasField(T, name)) @compileError("unknown manifest field " ++ @typeName(T) ++ "." ++ name);
                count += 1;
            }
        }
        for (std.meta.fields(T)) |field| {
            var found = false;
            for (std.meta.fields(@TypeOf(groups))) |group| {
                var tokens = std.mem.tokenizeScalar(u8, @field(groups, group.name), ' ');
                while (tokens.next()) |name| {
                    if (std.mem.eql(u8, name, field.name)) found = true;
                }
            }
            if (!found) @compileError("classify manifest field " ++ @typeName(T) ++ "." ++ field.name);
        }
        if (count != std.meta.fields(T).len) @compileError("duplicate field in " ++ @typeName(T));
    }
}

test "every manifest field has an entry point or tooling owner" {
    @setEvalBranchQuota(500_000);
    classify(RawManifest, .{
        .shared = "id name display_name description version icons permissions capabilities dock_visible single_instance images bridge web_engine webview_layer security windows shell commands menus shortcuts updates webview",
        .app_specific = "persist service_packages service_carrier service_pool_size theme theme_accent frontend assets",
        .tooling = "$schema publisher info_plist minimum_os_version platforms core_compiler cef file_associations url_schemes external_bin resources dmg installer signing",
    });
    classify(RawWebView, .{ .shared = "browser_shortcuts context_menu zoom swipe_navigation downloads permissions" });
    classify(RawWebViewPermissions, .{ .shared = "camera microphone geolocation notifications clipboard_read" });
    classify(RawBridge, .{ .shared = "commands" });
    classify(RawBridgeCommand, .{ .shared = "name permissions origins" });
    classify(RawSecurity, .{ .shared = "navigation webviews" });
    classify(RawWebViewSecurity, .{ .shared = "label allowed_origins permissions" });
    classify(RawWebViewPermissionOverrides, .{ .shared = "camera microphone geolocation notifications clipboard_read" });
    classify(RawNavigation, .{ .shared = "allowed_origins external_links" });
    classify(RawExternalLinks, .{ .shared = "action allowed_urls" });
    classify(RawImages, .{ .shared = "max_image_pixel_bytes" });
    classify(RawUpdates, .{ .shared = "feed_url public_key public_keys channels check_on_start mode" });
    classify(RawShortcut, .{ .shared = "id key modifiers" });
    classify(RawCommand, .{ .shared = "id title enabled checked" });
    classify(RawMenu, .{ .shared = "title items" });
    classify(RawMenuItem, .{ .shared = "label command key modifiers separator enabled checked" });
    const window = "window_drag_regions label title width height x y resizable restore_state titlebar transparent always_on_top click_through activate_on_show initially_hidden allows_fullscreen min_width min_height close_policy";
    classify(RawWindow, .{ .shared = window });
    classify(RawShell, .{ .shared = "windows", .app_specific = "chrome" });
    classify(RawShellWindow, .{ .shared = window ++ " restore_policy", .app_specific = "views" });
    classify(RawShellView, .{ .app_specific = "window_drag_regions label kind parent edge axis x y width height min_width min_height max_width max_height fill layer visible enabled role accessibility_label url text command gpu_backend gpu_pixel_format gpu_present_mode gpu_alpha_mode gpu_color_space gpu_vsync" });
    classify(RawShellChrome, .{ .app_specific = "tabs primary_action" });
    classify(RawShellTab, .{ .app_specific = "id label icon" });
    classify(RawShellPrimaryAction, .{ .app_specific = "id label icon" });
    classify(RawServicePackage, .{ .app_specific = "name version content_hash" });
    classify(RawPersist, .{ .app_specific = "version debounce_ms restore" });
    classify(RawPersistRestore, .{ .app_specific = "ok none err" });
    classify(RawFrontend, .{ .app_specific = "dist entry spa_fallback", .tooling = "dev" });
    classify(RawFrontendDev, .{ .tooling = "url command ready_path timeout_ms" });
    classify(RawAssets, .{ .app_specific = "images fonts" });
    classify(RawImageAsset, .{ .app_specific = "id path" });
    classify(RawFontAsset, .{ .app_specific = "id path" });
    classify(@FieldType(RawManifest, "info_plist"), .{ .tooling = "macos" });
    classify(@FieldType(RawManifest, "minimum_os_version"), .{ .tooling = "macos windows linux ios android" });
    classify(RawCef, .{ .tooling = "dir auto_install" });
    classify(RawSigning, .{ .tooling = "windows" });
    classify(RawWindowsSigning, .{ .tooling = "command" });
    classify(ExternalBin, .{ .tooling = "platforms path name entitlements" });
    classify(Resource, .{ .tooling = "platforms path target" });
    classify(RawFileAssociation, .{ .tooling = "name role extensions mime_types icon" });
    classify(RawUrlScheme, .{ .tooling = "scheme role" });
    classify(RawDmgPosition, .{ .tooling = "x y" });
    classify(RawDmgItem, .{ .tooling = "kind path name position" });
    classify(RawDmg, .{ .tooling = "volume_name background window_width window_height icon_size app_position applications_position applications_link items" });
    classify(RawInstaller, .{ .tooling = "install_mode allow_change_directory license languages desktop_shortcut run_after_finish hooks webview2 webview2_min_version sign_command" });
}
