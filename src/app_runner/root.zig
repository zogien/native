const std = @import("std");
const build_options = @import("build_options");
const native_sdk = @import("native_sdk");
const app_manifest = @import("app_manifest_zon");
const built_relational_migrations = @import("relational_migrations");
const window_placement = @import("window_placement.zig");
const manifest_commands = if (@hasField(@TypeOf(app_manifest), "commands")) app_manifest.commands else .{};
const manifest_shortcuts = if (@hasField(@TypeOf(app_manifest), "shortcuts")) app_manifest.shortcuts else .{};
const manifest_menus = if (@hasField(@TypeOf(app_manifest), "menus")) app_manifest.menus else .{};
const manifest_windows = if (@hasField(@TypeOf(app_manifest), "windows")) app_manifest.windows else .{};

fn manifestImagePixelBudget() usize {
    if (comptime !@hasField(@TypeOf(app_manifest), "images")) return native_sdk.max_registered_canvas_image_pixel_bytes;
    if (comptime !@hasField(@TypeOf(app_manifest.images), "max_image_pixel_bytes")) return native_sdk.max_registered_canvas_image_pixel_bytes;
    return app_manifest.images.max_image_pixel_bytes;
}

pub const app_assets = @import("app_assets.zig");
const web_resource = @import("web_resource.zig");
pub const WebResource = web_resource.WebResource;
pub const Frontend = @import("frontend_app.zig").Frontend;

test {
    _ = Frontend;
    _ = WebResource;
}

pub const StdoutTraceSink = struct {
    pub fn sink(self: *StdoutTraceSink) native_sdk.trace.Sink {
        return .{ .context = self, .write_fn = write };
    }

    fn write(context: *anyopaque, record: native_sdk.trace.Record) native_sdk.trace.WriteError!void {
        _ = context;
        // Never fail on an oversized record: a trace-formatting failure
        // inside dispatch must degrade (truncated output), not become an
        // error the platform callback treats as fatal.
        var buffer: [4096]u8 = undefined;
        std.debug.print("{s}\n", .{native_sdk.trace.formatTextBounded(record, &buffer)});
    }
};

pub const FilteredTraceSink = struct {
    child: native_sdk.trace.Sink,

    pub fn sink(self: *FilteredTraceSink) native_sdk.trace.Sink {
        return .{ .context = self, .write_fn = write };
    }

    fn write(context: *anyopaque, record: native_sdk.trace.Record) native_sdk.trace.WriteError!void {
        const self: *FilteredTraceSink = @ptrCast(@alignCast(context));
        if (!shouldTrace(record)) return;
        try self.child.write(record);
    }
};

/// Shared desktop defaults. Explicit empty lists, empty icon paths and
/// disabled policies are preserved. Capabilities come from the manifest.
pub fn manifestDefaults() RunOptions {
    return comptime defaults: {
        @setEvalBranchQuota(100_000);
        const security = if (@hasField(@TypeOf(app_manifest), "security")) app_manifest.security else .{};
        const navigation = if (@hasField(@TypeOf(security), "navigation")) security.navigation else .{};
        const external = if (@hasField(@TypeOf(navigation), "external_links")) navigation.external_links else .{};
        const frontend = if (@hasField(@TypeOf(app_manifest), "frontend")) app_manifest.frontend else .{};
        const display_name = manifestStringField("display_name");
        var options: RunOptions = .{
            .bundle_id = app_manifest.id,
            .app_name = app_manifest.name,
            .window_title = if (display_name.len > 0) display_name else app_manifest.name,
            .builtin_bridge = manifestBridgePolicy(),
            .security = .{ .permissions = manifestStringList(app_manifest, "permissions") },
        };
        // Grants come from security.permissions, including a caller's
        // explicit empty list. Do not retain a second fallback grant.
        options.builtin_bridge.permissions = &.{};
        if (@hasField(@TypeOf(navigation), "allowed_origins"))
            options.security.navigation.allowed_origins = manifestStringList(navigation, "allowed_origins");
        options.security.webviews = manifestWebViewPolicies(security);
        options.security.navigation.external_links = .{
            .action = if (@hasField(@TypeOf(external), "action"))
                std.meta.stringToEnum(native_sdk.security.ExternalLinkAction, external.action) orelse
                    @compileError("unknown external_links.action")
            else
                .deny,
            .allowed_urls = manifestStringList(external, "allowed_urls"),
        };
        if (@hasField(@TypeOf(frontend), "dist")) options.frontend.dist = frontend.dist;
        if (@hasField(@TypeOf(frontend), "entry")) options.frontend.entry = frontend.entry;
        if (@hasField(@TypeOf(frontend), "spa_fallback")) options.frontend.spa_fallback = frontend.spa_fallback;
        break :defaults options;
    };
}

/// Only a managed development launch may add the actual server origin.
/// Release binaries ignore the environment even for source selection.
pub fn manifestOptions(init: std.process.Init) !RunOptions {
    const options = manifestDefaults();
    if (@import("builtin").mode != .Debug or !@hasField(@TypeOf(app_manifest), "frontend")) return options;
    return withDevServer(options, init.arena.allocator(), init.environ_map.get(options.frontend.dev_url_env));
}

fn withDevServer(defaults: RunOptions, arena: std.mem.Allocator, server: ?[]const u8) !RunOptions {
    const url = server orelse return defaults;
    if (url.len == 0) return defaults;
    const uri = try std.Uri.parse(url);
    if (uri.host == null or uri.user != null or uri.password != null or
        !(std.ascii.eqlIgnoreCase(uri.scheme, "http") or std.ascii.eqlIgnoreCase(uri.scheme, "https")))
        return error.InvalidDevServerUrl;
    // Match the browser's origin serialization while keeping the full
    // URL (including case-sensitive paths and queries) for navigation.
    const default_port: u16 = if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) 80 else 443;
    const origin = try std.fmt.allocPrint(arena, "{f}", .{uri.fmt(.{ .scheme = true, .authority = true, .port = uri.port != default_port })});
    _ = std.ascii.lowerString(origin, origin);
    var options = defaults;
    options.frontend_url = url;
    const origins = defaults.security.navigation.allowed_origins;
    // Page launches require an exact origin even when navigation allows "*".
    for (origins) |allowed| {
        if (std.mem.eql(u8, allowed, origin)) return options;
    }
    const extended = try arena.alloc([]const u8, origins.len + 1);
    @memcpy(extended[0..origins.len], origins);
    extended[origins.len] = origin;
    options.security.navigation.allowed_origins = extended;
    return options;
}

pub const RunOptions = struct {
    app_name: []const u8,
    window_title: []const u8 = "",
    bundle_id: []const u8,
    /// Empty uses the host default (the embedded resource on Windows).
    icon_path: []const u8 = native_sdk.canvas.app_icon.windowIcon(manifestStringList(app_manifest, "icons"), @import("builtin").os.tag),
    frontend: native_sdk.frontend.Config = .{},
    frontend_url: ?[]const u8 = null,
    web_resource: ?WebResource = null,
    default_frame: native_sdk.geometry.RectF = native_sdk.geometry.RectF.init(0, 0, 1100, 760),
    restore_state: bool = true,
    restore_policy: native_sdk.WindowRestorePolicy = .clamp_to_visible_screen,
    initial_placement: native_sdk.WindowInitialPlacement = .default,
    bridge: ?native_sdk.BridgeDispatcher = null,
    builtin_bridge: native_sdk.BridgePolicy = .{},
    js_window_api: bool = false,
    security: native_sdk.SecurityPolicy = .{},
    commands: ?[]const native_sdk.Command = null,
    menus: ?[]const native_sdk.Menu = null,
    shortcuts: ?[]const native_sdk.Shortcut = null,
    /// Filled by `runWithOptions` from the manifest capability. App entry
    /// points do not set this themselves; the field only carries the owned
    /// binding uniformly into each platform's runtime options.
    record_store: ?native_sdk.RecordStoreBinding = null,
    relational_store: ?native_sdk.RelationalStoreBinding = null,
    credentials_enabled: bool = manifestDeclaresCredentials(),
    file_access: ?native_sdk.FileAccessBinding = null,
    /// Migration/testing switch. Shipping defaults to the final enforced
    /// posture; set false for the preceding warn-only behavior.
    file_access_enforce: bool = true,
    /// Explicit compatibility capability for an app's former data identity.
    legacy_data_directory: bool = false,
    relational_migrations: []const native_sdk.relational_store.Migration = &built_relational_migrations.migrations,
    /// The app's directories, when the entry point resolved them before
    /// calling `runWithOptions` (`resolveAppData`); null resolves them
    /// there. Every path the runner uses comes from this one value.
    app_data: ?*const native_sdk.app_dirs.AppData = null,

    pub fn frontendSource(self: RunOptions) native_sdk.WebViewSource {
        if (self.frontend_url) |url| return native_sdk.WebViewSource.url(url);
        return native_sdk.frontend.productionSource(self.frontend);
    }

    fn appInfo(self: RunOptions, buffers: *StateBuffers) native_sdk.AppInfo {
        var info: native_sdk.AppInfo = .{
            .app_name = self.app_name,
            // The identity the OS shows (application menu, Dock, About
            // panel) reads straight from app.zon at comptime, so dev
            // runs carry the same display name and version a packaged
            // bundle gets from its Info.plist.
            .display_name = manifestStringField("display_name"),
            .version = manifestStringField("version"),
            .description = manifestStringField("description"),
            .has_web_content = manifestHasWebContent(),
            .webview_inspection = if (@hasDecl(build_options, "webview_inspection"))
                build_options.webview_inspection orelse (@import("builtin").mode == .Debug)
            else
                @import("builtin").mode == .Debug,
            .webview_browser_shortcuts = manifestWebViewSetting("browser_shortcuts", true),
            .webview_context_menu = manifestWebViewContextMenu(),
            .webview_zoom = manifestWebViewSetting("zoom", false),
            .webview_swipe_navigation = manifestWebViewSetting("swipe_navigation", false),
            .webview_downloads = manifestWebViewDownloads(),
            .webview_permissions = manifestWebViewPermissions(),
            .declares_tray = manifestDeclaresTrayCapability(),
            .dock_visible = manifestDockVisible(),
            .window_title = self.window_title,
            .bundle_id = self.bundle_id,
            .icon_path = self.icon_path,
            .update_feed_url = manifestUpdateString("feed_url"),
            .update_channels = manifestUpdateChannels(),
            .update_state_dir = if (self.app_data) |data| data.state else null,
            .update_public_key = manifestUpdatePublicKeys(),
            .update_check_on_start = manifestUpdateCheckOnStart(),
            .update_mode = manifestUpdateMode(),
            .web_profile = webProfile(self.app_data),
            .main_window = .{
                .id = 1,
                .label = "main",
                .title = self.window_title,
                .default_frame = self.default_frame,
                .restore_state = self.restore_state,
                .restore_policy = self.restore_policy,
                .initial_placement = self.initial_placement,
            },
        };
        const windows = manifestWindowOptions(buffers);
        if (windows.len > 0) {
            info.main_window = windows[0];
            info.windows = windows;
        } else {
            // Scene-first apps declare their one window under
            // `.shell.windows` — the startup window the host creates
            // adopts that declaration when the scene loads, but its
            // CHROME is fixed at create time, so the manifest's
            // titlebar style threads through here. Same for visibility:
            // a canvas-first startup window is created ordered-out and
            // shown after its first canvas frame presents, so launch
            // never flashes a blank window.
            info.main_window.default_frame = manifestShellStartupFrame(info.main_window.default_frame);
            info.main_window.restore_state = manifestShellStartupRestoreState(info.main_window.restore_state);
            info.main_window.titlebar = manifestShellStartupTitlebar();
            info.main_window.resizable = manifestShellStartupResizable();
            info.main_window.restore_policy = manifestShellStartupRestorePolicy(info.main_window.restore_policy);
            info.main_window.initial_placement = manifestShellStartupInitialPlacement(info.main_window.initial_placement);
            info.main_window.show = manifestShellStartupShowMode();
            info.main_window.transparent = manifestShellStartupBool("transparent", false);
            info.main_window.always_on_top = manifestShellStartupBool("always_on_top", false);
            info.main_window.click_through = manifestShellStartupBool("click_through", false);
            info.main_window.activate_on_show = manifestShellStartupBool("activate_on_show", true);
            info.main_window.allows_fullscreen = manifestShellStartupBool("allows_fullscreen", true);
            info.main_window.window_drag_regions = manifestShellStartupBool("window_drag_regions", false);
            // Min-size floors ride the create call like the titlebar:
            // the scene re-applies size/title later, but the window's
            // enforced floor is host state from the first frame on.
            info.main_window.min_width = manifestShellStartupMinSize("min_width");
            info.main_window.min_height = manifestShellStartupMinSize("min_height");
            // Close handling is host window state like the titlebar:
            // the manifest's declaration rides the host create.
            info.main_window.close_policy = manifestShellStartupClosePolicy();
        }
        return info;
    }

    fn resolvedShortcuts(self: RunOptions, storage: *ShortcutStorage) []const native_sdk.Shortcut {
        return self.shortcuts orelse storage.fromManifest();
    }

    fn resolvedCommands(self: RunOptions, storage: *CommandStorage) []const native_sdk.Command {
        return self.commands orelse storage.fromManifest();
    }

    fn resolvedMenus(self: RunOptions, storage: *MenuStorage) []const native_sdk.Menu {
        return self.menus orelse storage.fromManifest();
    }
};

/// The web profile the hosts receive: the resolved one, or `.unresolved`
/// (the platform layer then derives the default itself).
fn webProfile(app_data: ?*const native_sdk.app_dirs.AppData) native_sdk.platform.WebProfile {
    const data = app_data orelse return .unresolved;
    return .resolved(data.isOverride(), data.web_profile);
}

/// Resolves the app's directories once per process, at startup
/// (`app_dirs.app_data.forLaunch`): the platform conventions, or
/// everything under a `--native-data-dir` / `NATIVE_SDK_DATA_DIR` root.
/// An unusable override ends the launch here with exit code 2 and a
/// message naming the problem; the SDK never falls back to the default
/// directories behind it.
pub fn resolveAppData(init: std.process.Init, bundle_id: []const u8, app_name: []const u8) native_sdk.app_dirs.AppData {
    return native_sdk.app_dirs.app_data.forLaunch(init, .{
        .bundle_id = bundle_id,
        .app_name = app_name,
        .web_engine = if (webEngine() == .chromium) .chromium else .system,
    });
}

fn manifestUpdateString(comptime field: []const u8) []const u8 {
    if (comptime !@hasField(@TypeOf(app_manifest), "updates")) return "";
    const updates = app_manifest.updates;
    if (comptime !@hasField(@TypeOf(updates), field)) return "";
    const value = @field(updates, field);
    return switch (@typeInfo(@TypeOf(value))) {
        .optional => value orelse "",
        else => value,
    };
}

/// The trusted update keys the updater verifies feeds against:
/// `public_key` followed by any `public_keys`, comma-joined.
fn manifestUpdatePublicKeys() []const u8 {
    const primary = comptime manifestUpdateString("public_key");
    if (comptime primary.len == 0) return "";
    if (comptime !@hasField(@TypeOf(app_manifest.updates), "public_keys")) return primary;
    comptime var keys: []const u8 = primary;
    inline for (app_manifest.updates.public_keys) |key| keys = keys ++ "," ++ key;
    return keys;
}

fn manifestUpdateChannels() []const []const u8 {
    if (comptime !@hasField(@TypeOf(app_manifest), "updates")) return &.{};
    if (comptime !@hasField(@TypeOf(app_manifest.updates), "channels")) return &.{};
    const names = comptime blk: {
        var list: [app_manifest.updates.channels.len][]const u8 = undefined;
        for (app_manifest.updates.channels, 0..) |name, i| list[i] = name;
        break :blk list;
    };
    return &names;
}

fn manifestUpdateCheckOnStart() bool {
    if (comptime !@hasField(@TypeOf(app_manifest), "updates")) return false;
    if (comptime !@hasField(@TypeOf(app_manifest.updates), "check_on_start")) return false;
    return app_manifest.updates.check_on_start;
}

fn manifestUpdateMode() native_sdk.platform.UpdateMode {
    if (comptime !@hasField(@TypeOf(app_manifest), "updates")) return .host;
    if (comptime !@hasField(@TypeOf(app_manifest.updates), "mode")) return .host;
    return comptime std.meta.stringToEnum(native_sdk.platform.UpdateMode, app_manifest.updates.mode) orelse
        @compileError("app manifest updates.mode must be \"host\" or \"app\"");
}

const CommandStorage = struct {
    commands: [native_sdk.app_manifest.max_commands]native_sdk.Command = undefined,

    fn fromManifest(self: *CommandStorage) []const native_sdk.Command {
        comptime {
            if (manifest_commands.len > native_sdk.app_manifest.max_commands) {
                @compileError("app.zon defines too many commands");
            }
        }

        inline for (manifest_commands, 0..) |command, index| {
            self.commands[index] = .{
                .id = command.id,
                .title = if (@hasField(@TypeOf(command), "title")) command.title else "",
                .enabled = if (@hasField(@TypeOf(command), "enabled")) command.enabled else true,
                .checked = if (@hasField(@TypeOf(command), "checked")) command.checked else false,
            };
        }
        return self.commands[0..manifest_commands.len];
    }
};

const MenuStorage = struct {
    menus: [native_sdk.platform.max_menus]native_sdk.Menu = undefined,
    items: [native_sdk.platform.max_menu_items]native_sdk.MenuItem = undefined,

    fn fromManifest(self: *MenuStorage) []const native_sdk.Menu {
        comptime {
            if (manifest_menus.len > native_sdk.platform.max_menus) {
                @compileError("app.zon defines too many menus");
            }
            var item_count: usize = 0;
            for (manifest_menus) |menu| {
                const items = if (@hasField(@TypeOf(menu), "items")) menu.items else .{};
                item_count += items.len;
            }
            if (item_count > native_sdk.platform.max_menu_items) {
                @compileError("app.zon defines too many menu items");
            }
        }

        var item_index: usize = 0;
        inline for (manifest_menus, 0..) |menu, menu_index| {
            const items = if (@hasField(@TypeOf(menu), "items")) menu.items else .{};
            const first_item = item_index;
            inline for (items) |item| {
                self.items[item_index] = menuItem(item);
                item_index += 1;
            }
            self.menus[menu_index] = .{
                .title = menu.title,
                .items = self.items[first_item..item_index],
            };
        }
        return self.menus[0..manifest_menus.len];
    }
};

const ShortcutStorage = struct {
    shortcuts: [native_sdk.platform.max_shortcuts]native_sdk.Shortcut = undefined,

    fn fromManifest(self: *ShortcutStorage) []const native_sdk.Shortcut {
        comptime {
            if (manifest_shortcuts.len > native_sdk.platform.max_shortcuts) {
                @compileError("app.zon defines too many shortcuts");
            }
        }

        inline for (manifest_shortcuts, 0..) |shortcut, index| {
            self.shortcuts[index] = .{
                .id = shortcut.id,
                .key = shortcut.key,
                .modifiers = shortcutModifiers(shortcut),
            };
        }
        return self.shortcuts[0..manifest_shortcuts.len];
    }
};

fn manifestWindowOptions(buffers: *StateBuffers) []const native_sdk.WindowOptions {
    comptime {
        if (manifest_windows.len > native_sdk.platform.max_windows) {
            @compileError("app.zon defines too many windows");
        }
    }

    inline for (manifest_windows, 0..) |window, index| {
        buffers.restored_windows[index] = manifestWindow(window, index);
    }
    return buffers.restored_windows[0..manifest_windows.len];
}

fn manifestWindow(comptime window: anytype, comptime index: usize) native_sdk.WindowOptions {
    return .{
        .id = index + 1,
        .label = windowLabel(window, index),
        .title = windowTitle(window),
        .default_frame = native_sdk.geometry.RectF.init(
            windowFloat(window, "x", 0),
            windowFloat(window, "y", 0),
            windowFloat(window, "width", 720),
            windowFloat(window, "height", 480),
        ),
        .resizable = windowBool(window, "resizable", true),
        .restore_state = windowBool(window, "restore_state", true),
        .restore_policy = windowRestorePolicy(window),
        .initial_placement = if (windowHasExplicitOrigin(window)) .explicit else .default,
        .titlebar = windowTitlebarStyle(window),
        .show = if (windowBool(window, "initially_hidden", false)) .hidden else .immediate,
        .transparent = windowBool(window, "transparent", false),
        .always_on_top = windowBool(window, "always_on_top", false),
        .click_through = windowBool(window, "click_through", false),
        .activate_on_show = windowBool(window, "activate_on_show", true),
        .allows_fullscreen = windowBool(window, "allows_fullscreen", true),
        .window_drag_regions = windowBool(window, "window_drag_regions", false),
        .min_width = windowMinSize(window, "min_width"),
        .min_height = windowMinSize(window, "min_height"),
        .close_policy = windowClosePolicy(window),
    };
}

/// Window-enforced content min-size floor from app.zon. Validated at
/// comptime like the titlebar style: a negative floor is an authoring
/// error, not a silent clamp.
fn windowMinSize(comptime window: anytype, comptime field: []const u8) f32 {
    const value: f32 = comptime windowFloat(window, field, 0);
    comptime {
        if (!(value >= 0)) @compileError("app.zon window " ++ field ++ " must be non-negative");
    }
    return value;
}

fn windowTitlebarStyle(comptime window: anytype) native_sdk.WindowTitlebarStyle {
    if (comptime !@hasField(@TypeOf(window), "titlebar")) return .standard;
    const value = window.titlebar;
    if (comptime std.mem.eql(u8, value, "standard")) return .standard;
    if (comptime std.mem.eql(u8, value, "hidden_inset")) return .hidden_inset;
    if (comptime std.mem.eql(u8, value, "hidden_inset_tall")) return .hidden_inset_tall;
    if (comptime std.mem.eql(u8, value, "chromeless")) return .chromeless;
    @compileError("unknown app.zon window titlebar style");
}

/// The startup window's titlebar style for scene-first apps: app.zon's
/// `.shell.windows[0].titlebar`. Chrome cannot change after the host
/// creates the window, so it must ride the create call — unlike
/// size/title, which the loading scene re-applies.
fn manifestShellStartupTitlebar() native_sdk.WindowTitlebarStyle {
    if (comptime !@hasField(@TypeOf(app_manifest), "shell")) return .standard;
    const shell = app_manifest.shell;
    if (comptime !@hasField(@TypeOf(shell), "windows")) return .standard;
    if (comptime shell.windows.len == 0) return .standard;
    return windowTitlebarStyle(shell.windows[0]);
}

/// The startup window's resizability for scene-first apps: like the
/// titlebar style, resizable is window chrome fixed at create time.
fn manifestShellStartupResizable() bool {
    if (comptime !@hasField(@TypeOf(app_manifest), "shell")) return true;
    const shell = app_manifest.shell;
    if (comptime !@hasField(@TypeOf(shell), "windows")) return true;
    if (comptime shell.windows.len == 0) return true;
    return windowBool(shell.windows[0], "resizable", true);
}

/// One creation-time boolean from app.zon's first shell window. Overlay
/// presentation must reach the host before the startup window is shown;
/// applying it after scene load would allow a focus/opaque flash.
fn manifestShellStartupBool(comptime field: []const u8, comptime default_value: bool) bool {
    if (comptime !@hasField(@TypeOf(app_manifest), "shell")) return default_value;
    const shell = app_manifest.shell;
    if (comptime !@hasField(@TypeOf(shell), "windows")) return default_value;
    if (comptime shell.windows.len == 0) return default_value;
    return windowBool(shell.windows[0], field, default_value);
}

/// The startup window's close policy for scene-first apps: app.zon's
/// `.shell.windows[0].close_policy`. Like the titlebar, close handling
/// is host window state fixed at create time.
fn manifestShellStartupClosePolicy() native_sdk.WindowClosePolicy {
    if (comptime !@hasField(@TypeOf(app_manifest), "shell")) return .quit;
    const shell = app_manifest.shell;
    if (comptime !@hasField(@TypeOf(shell), "windows")) return .quit;
    if (comptime shell.windows.len == 0) return .quit;
    return windowClosePolicy(shell.windows[0]);
}

/// The startup window's content min-size floor for scene-first apps:
/// app.zon's `.shell.windows[0].min_width`/`.min_height` (0 = none).
fn manifestShellStartupMinSize(comptime field: []const u8) f32 {
    if (comptime !@hasField(@TypeOf(app_manifest), "shell")) return 0;
    const shell = app_manifest.shell;
    if (comptime !@hasField(@TypeOf(shell), "windows")) return 0;
    if (comptime shell.windows.len == 0) return 0;
    return windowMinSize(shell.windows[0], field);
}

/// Present-before-show for the STARTUP window: when app.zon's first
/// shell window hosts a canvas (`gpu_surface` view), the host creates
/// it ordered-out and it becomes visible after the first canvas frame
/// presents. Webview-first startup windows keep immediate visibility.
fn manifestShellStartupShowMode() native_sdk.WindowShowMode {
    if (comptime !@hasField(@TypeOf(app_manifest), "shell")) return .immediate;
    const shell = app_manifest.shell;
    if (comptime !@hasField(@TypeOf(shell), "windows")) return .immediate;
    if (comptime shell.windows.len == 0) return .immediate;
    const window = shell.windows[0];
    if (comptime windowBool(window, "initially_hidden", false)) return .hidden;
    if (comptime !@hasField(@TypeOf(window), "views")) return .immediate;
    inline for (window.views) |view| {
        if (comptime @hasField(@TypeOf(view), "kind")) {
            if (comptime std.mem.eql(u8, view.kind, "gpu_surface")) return .on_first_present;
        }
    }
    return .immediate;
}

/// A top-level app.zon string field (`display_name`, `version`,
/// `description`), or "" when the manifest omits it — optional identity
/// stays optional all the way into `AppInfo`.
fn manifestStringField(comptime field: []const u8) []const u8 {
    if (comptime !@hasField(@TypeOf(app_manifest), field)) return "";
    const value = @field(app_manifest, field);
    if (comptime @TypeOf(value) == @TypeOf(null)) return "";
    return value;
}

/// The theme pack app.zon selects (`theme = "geist"`), resolved at
/// comptime so an unknown name is a build error naming the field and
/// the valid packs — never a silent fallback. Absent means the house
/// register. Apps hand this to their `UiApp` options' `theme` field;
/// the pack then composes with the live system appearance, so packed
/// apps still re-theme on the OS light/dark flip.
pub fn manifestThemePack() native_sdk.canvas.ThemePack {
    if (comptime !@hasField(@TypeOf(app_manifest), "theme")) return .house;
    const name: []const u8 = app_manifest.theme;
    return comptime native_sdk.canvas.ThemePack.fromName(name) orelse
        @compileError("unknown app.zon theme \"" ++ name ++ "\" — expected one of: house, geist");
}

/// The manifest's ONE-accent brand override (`theme_accent = "#df2670"`),
/// resolved at comptime so a malformed value is a build error naming the
/// field — never a silent fallback. Absent means the pack's own accent.
/// Apps hand this to their `UiApp` options' `theme_accent` field; the
/// runtime layers `canvas.accentOverrides` over the resolved pack (and
/// skips it under high contrast — accessibility beats brand).
pub fn manifestThemeAccent() ?native_sdk.canvas.Color {
    if (comptime !@hasField(@TypeOf(app_manifest), "theme_accent")) return null;
    const value: []const u8 = app_manifest.theme_accent;
    return comptime parseHexColor(value) orelse
        @compileError("invalid app.zon theme_accent \"" ++ value ++ "\" — expected a #rrggbb hex color");
}

fn parseHexColor(comptime value: []const u8) ?native_sdk.canvas.Color {
    comptime {
        if (value.len != 7 or value[0] != '#') return null;
        var channels: [3]u8 = undefined;
        for (&channels, 0..) |*channel, index| {
            channel.* = std.fmt.parseInt(u8, value[1 + index * 2 .. 3 + index * 2], 16) catch return null;
        }
        return native_sdk.canvas.Color.rgb8(channels[0], channels[1], channels[2]);
    }
}

/// Whether app.zon declares web content — the shared declare-to-use
/// contract (`native_sdk.app_manifest.web_layer`) over the comptime
/// manifest import: a `.frontend` block, the `"webview"` capability, a
/// `.shell` webview view, or `.web_engine = "chromium"`. Hosts build
/// honest default menus from this — web items like Reload only exist
/// when a webview can answer them, so canvas-only apps never ship dead
/// menu items.
fn manifestHasWebContent() bool {
    return manifestWebDeclaration() != null;
}

/// The first web declaration visible in app.zon, evaluated at comptime.
/// The engine input here is the MANIFEST engine: the runner never sees
/// the `-Dweb-engine` flag, so an engine resolved to Chromium by flag
/// alone is out of this boundary's reach — the standard build graph
/// (build/app.zig), which does see the flag, owns that configure-time
/// error. See the contract's module doc for the full ownership split.
fn manifestWebDeclaration() ?native_sdk.app_manifest.web_layer.Declaration {
    const engine: native_sdk.app_manifest.WebEngine = comptime blk: {
        if (!@hasField(@TypeOf(app_manifest), "web_engine")) break :blk .system;
        break :blk native_sdk.app_manifest.web_layer.parseWebEngine(app_manifest.web_engine) orelse .system;
    };
    return comptime native_sdk.app_manifest.web_layer.webDeclaration(app_manifest, engine);
}

/// Whether this build ships the embedded web layer. The standard build
/// graph (build/app.zig) infers it from app.zon and passes it through
/// build options; an options module from an older hand-rolled build.zig
/// that predates the option keeps the layer — over-inclusion is safe.
fn webLayerEnabled() bool {
    if (comptime !@hasDecl(build_options, "web_layer")) return true;
    return build_options.web_layer;
}

// The runner-side half of the reject-conflicts contract: a build that
// excludes the web layer while app.zon declares web use must fail at
// compile time here too, so a hand-rolled build graph that bypasses the
// standard configure-time error still cannot ship an app whose declared
// webviews would fail at runtime. The guard covers every declaration
// visible in the manifest; only a Chromium engine resolved from the
// `-Dweb-engine` flag is invisible here, and that conflict is already a
// configure-time error in the graph that resolved the flag.
comptime {
    if (!webLayerEnabled()) {
        if (manifestWebDeclaration()) |declaration| {
            @compileError("this build excludes the web layer (-Dweb-layer=exclude or a custom build graph) but app.zon declares web use (" ++ declaration.text() ++ "); remove the exclude or drop the web declaration");
        }
    }
}

fn windowLabel(comptime window: anytype, comptime index: usize) []const u8 {
    if (comptime @hasField(@TypeOf(window), "label")) return window.label;
    return if (index == 0) "main" else "window";
}

fn windowTitle(comptime window: anytype) []const u8 {
    if (comptime !@hasField(@TypeOf(window), "title")) return "";
    const title = window.title;
    if (comptime @TypeOf(title) == @TypeOf(null)) return "";
    return title;
}

fn windowFloat(comptime window: anytype, comptime field: []const u8, comptime default_value: f32) f32 {
    if (comptime @hasField(@TypeOf(window), field)) return @field(window, field);
    return default_value;
}

fn windowBool(comptime window: anytype, comptime field: []const u8, comptime default_value: bool) bool {
    if (comptime @hasField(@TypeOf(window), field)) return @field(window, field);
    return default_value;
}

fn windowRestorePolicy(comptime window: anytype) native_sdk.WindowRestorePolicy {
    if (comptime !@hasField(@TypeOf(window), "restore_policy")) return .clamp_to_visible_screen;
    const value = window.restore_policy;
    if (comptime std.mem.eql(u8, value, "clamp_to_visible_screen")) return .clamp_to_visible_screen;
    if (comptime std.mem.eql(u8, value, "center_on_primary")) return .center_on_primary;
    @compileError("unknown app.zon window restore_policy");
}

fn windowHasExplicitOrigin(comptime window: anytype) bool {
    return @hasField(@TypeOf(window), "x") or @hasField(@TypeOf(window), "y");
}

/// The host creates the first scene window before the scene loads, so its
/// authored frame must ride AppInfo with the other creation-time options.
/// Omitted fields preserve RunOptions' direct-SDK fallback independently.
fn manifestShellStartupFrame(fallback: native_sdk.geometry.RectF) native_sdk.geometry.RectF {
    if (comptime !@hasField(@TypeOf(app_manifest), "shell")) return fallback;
    const shell = app_manifest.shell;
    if (comptime !@hasField(@TypeOf(shell), "windows")) return fallback;
    if (comptime shell.windows.len == 0) return fallback;
    const window = shell.windows[0];
    return native_sdk.geometry.RectF.init(
        windowFloatFallback(window, "x", fallback.x),
        windowFloatFallback(window, "y", fallback.y),
        windowFloatFallback(window, "width", fallback.width),
        windowFloatFallback(window, "height", fallback.height),
    );
}

fn windowFloatFallback(comptime window: anytype, comptime field: []const u8, fallback: f32) f32 {
    if (comptime @hasField(@TypeOf(window), field)) return @field(window, field);
    return fallback;
}

fn manifestShellStartupRestoreState(fallback: bool) bool {
    if (comptime !@hasField(@TypeOf(app_manifest), "shell")) return fallback;
    const shell = app_manifest.shell;
    if (comptime !@hasField(@TypeOf(shell), "windows")) return fallback;
    if (comptime shell.windows.len == 0) return fallback;
    const window = shell.windows[0];
    if (comptime @hasField(@TypeOf(window), "restore_state")) return window.restore_state;
    return fallback;
}

fn manifestShellStartupRestorePolicy(fallback: native_sdk.WindowRestorePolicy) native_sdk.WindowRestorePolicy {
    if (comptime !@hasField(@TypeOf(app_manifest), "shell")) return fallback;
    const shell = app_manifest.shell;
    if (comptime !@hasField(@TypeOf(shell), "windows")) return fallback;
    if (comptime shell.windows.len == 0) return fallback;
    const window = shell.windows[0];
    const declared: ?native_sdk.WindowRestorePolicy = if (comptime @hasField(@TypeOf(window), "restore_policy")) windowRestorePolicy(window) else null;
    return window_placement.applyShellRestorePolicy(fallback, declared);
}

fn manifestShellStartupInitialPlacement(fallback: native_sdk.WindowInitialPlacement) native_sdk.WindowInitialPlacement {
    if (comptime !@hasField(@TypeOf(app_manifest), "shell")) return fallback;
    const shell = app_manifest.shell;
    if (comptime !@hasField(@TypeOf(shell), "windows")) return fallback;
    if (comptime shell.windows.len == 0) return fallback;
    return window_placement.applyShellInitialPlacement(fallback, windowHasExplicitOrigin(shell.windows[0]));
}

/// What the window's close affordance does, from app.zon. `.hide` is
/// validated against the TARGET platform at comptime: a host with no
/// affordance to bring a hidden window back (GTK has no status item;
/// windows without a declared tray, since hiding removes the taskbar
/// entry and windows has no dock) refuses the declaration here, at
/// build time, instead of stranding a hidden window at runtime.
fn windowClosePolicy(comptime window: anytype) native_sdk.WindowClosePolicy {
    if (comptime !@hasField(@TypeOf(window), "close_policy")) return .quit;
    const value = window.close_policy;
    if (comptime std.mem.eql(u8, value, "quit")) return .quit;
    if (comptime std.mem.eql(u8, value, "hide")) {
        if (comptime std.mem.eql(u8, build_options.platform, "linux")) {
            @compileError("app.zon window close_policy \"hide\" is not supported on linux: the GTK host has no status item (tray), so nothing could bring the hidden window back - declare \"quit\" (the default), or scope the .hide declaration to macos/windows builds");
        }
        if (comptime std.mem.eql(u8, build_options.platform, "windows")) {
            if (comptime !manifestDeclaresTrayCapability()) {
                @compileError("app.zon window close_policy \"hide\" on windows requires the \"tray\" capability: hiding removes the taskbar entry and windows has no dock-reopen path, so only a status item (tray) could bring the hidden window back - add \"tray\" to .capabilities and install a status item, or declare \"quit\" (the default); macos needs no capability because the dock reopen path always exists");
            }
        }
        return .hide;
    }
    @compileError("unknown app.zon window close_policy - supported values: \"quit\" (close really closes; the default) and \"hide\" (the menu-bar-app shape: close hides the window and the app keeps running)");
}

/// Whether app.zon declares the "tray" capability — the status item
/// `.hide` leans on where the OS has no built-in re-show affordance.
/// Evaluated at comptime over the manifest import, like the web scan.
fn manifestDeclaresTrayCapability() bool {
    if (comptime !@hasField(@TypeOf(app_manifest), "capabilities")) return false;
    inline for (app_manifest.capabilities) |capability| {
        const name: []const u8 = capability;
        if (comptime std.mem.eql(u8, name, "tray")) return true;
    }
    return false;
}

/// Initial Dock/app-switcher presence. The validation is repeated at
/// comptime so a custom/ejected build cannot bypass the same safety
/// rule as `native validate` and strand an accessory app with no tray.
fn manifestDockVisible() bool {
    const visible = if (comptime @hasField(@TypeOf(app_manifest), "dock_visible")) app_manifest.dock_visible else true;
    if (comptime !visible and !manifestDeclaresTrayCapability()) {
        @compileError("app.zon dock_visible = false requires the \"tray\" capability: an accessory app has no Dock/app-switcher route back to hidden windows - add \"tray\" to .capabilities and install a status item, or keep dock_visible = true (the default)");
    }
    return visible;
}

/// app.zon `webview.<name>` (`browser_shortcuts`, `zoom`,
/// `swipe_navigation`), or its default when the manifest leaves it out.
fn manifestWebViewSetting(comptime name: []const u8, comptime default_value: bool) bool {
    if (comptime !@hasField(@TypeOf(app_manifest), "webview")) return default_value;
    if (comptime !@hasField(@TypeOf(app_manifest.webview), name)) return default_value;
    return @field(app_manifest.webview, name);
}

/// app.zon `webview.context_menu`: "browser" (the default), "edit" or
/// "none".
fn manifestWebViewContextMenu() native_sdk.platform.WebViewContextMenu {
    if (comptime !@hasField(@TypeOf(app_manifest), "webview")) return .browser;
    if (comptime !@hasField(@TypeOf(app_manifest.webview), "context_menu")) return .browser;
    return comptime std.meta.stringToEnum(native_sdk.platform.WebViewContextMenu, app_manifest.webview.context_menu) orelse
        @compileError("app manifest webview.context_menu must be \"browser\", \"edit\" or \"none\"");
}

/// app.zon `webview.downloads`: "ask" (the default), "downloads_folder"
/// or "deny".
fn manifestWebViewDownloads() native_sdk.platform.WebViewDownloads {
    if (comptime !@hasField(@TypeOf(app_manifest), "webview")) return .ask;
    if (comptime !@hasField(@TypeOf(app_manifest.webview), "downloads")) return .ask;
    return comptime std.meta.stringToEnum(native_sdk.platform.WebViewDownloads, app_manifest.webview.downloads) orelse
        @compileError("app manifest webview.downloads must be \"ask\", \"downloads_folder\" or \"deny\"");
}

fn manifestWebViewPolicies(comptime security: anytype) []const native_sdk.WebViewPolicy {
    comptime {
        if (!@hasField(@TypeOf(security), "webviews")) return &.{};
        var views: []const native_sdk.WebViewPolicy = &.{};
        for (security.webviews) |view| {
            var policy: native_sdk.WebViewPolicy = .{
                .label = view.label,
                .allowed_origins = manifestStringList(view, "allowed_origins"),
            };
            if (@hasField(@TypeOf(view), "permissions")) {
                for (std.meta.fields(native_sdk.platform.WebViewPermissions)) |field| {
                    if (@hasField(@TypeOf(view.permissions), field.name)) {
                        @field(policy.permissions, field.name) = std.meta.stringToEnum(native_sdk.platform.WebViewPermissionPolicy, @field(view.permissions, field.name)) orelse
                            @compileError("security.webviews permissions must be ask, allow or deny");
                    }
                }
            }
            views = views ++ &[_]native_sdk.WebViewPolicy{policy};
        }
        return views;
    }
}

/// app.zon `webview.permissions`: "ask" (the default), "allow" or "deny"
/// for each kind it names.
fn manifestWebViewPermissions() native_sdk.platform.WebViewPermissions {
    comptime var permissions: native_sdk.platform.WebViewPermissions = .{};
    if (comptime !@hasField(@TypeOf(app_manifest), "webview")) return permissions;
    if (comptime !@hasField(@TypeOf(app_manifest.webview), "permissions")) return permissions;
    inline for (comptime std.meta.fields(native_sdk.platform.WebViewPermissions)) |field| {
        if (comptime @hasField(@TypeOf(app_manifest.webview.permissions), field.name)) {
            @field(permissions, field.name) = comptime std.meta.stringToEnum(native_sdk.platform.WebViewPermissionPolicy, @field(app_manifest.webview.permissions, field.name)) orelse
                @compileError("app manifest webview.permissions." ++ field.name ++ " must be \"ask\", \"allow\" or \"deny\"");
        }
    }
    return permissions;
}

/// Whether app.zon declares the Tier-2 record store. This is comptime so
/// apps without the capability never analyze the SQLite open/deinit path.
fn manifestDeclaresStore() bool {
    if (comptime !@hasField(@TypeOf(app_manifest), "capabilities")) return false;
    inline for (app_manifest.capabilities) |capability| {
        const name: []const u8 = capability;
        if (comptime std.mem.eql(u8, name, "store")) return true;
    }
    return false;
}

fn manifestDeclaresSqlite() bool {
    if (comptime !@hasField(@TypeOf(app_manifest), "capabilities")) return false;
    inline for (app_manifest.capabilities) |capability| {
        const name: []const u8 = capability;
        if (comptime std.mem.eql(u8, name, "sqlite")) return true;
    }
    return false;
}

fn manifestDeclaresCredentials() bool {
    if (comptime !@hasField(@TypeOf(app_manifest), "capabilities")) return false;
    inline for (app_manifest.capabilities) |capability| {
        const name: []const u8 = capability;
        if (comptime std.mem.eql(u8, name, "credentials")) return true;
    }
    return false;
}

/// Built-in bridge rules declared in app.json or app.zon.
pub fn manifestBridgePolicy() native_sdk.BridgePolicy {
    return comptime policy: {
        if (!@hasField(@TypeOf(app_manifest), "bridge") or !@hasField(@TypeOf(app_manifest.bridge), "commands")) break :policy .{};
        var rules: []const native_sdk.BridgeCommandPolicy = &.{};
        for (app_manifest.bridge.commands) |command| {
            rules = rules ++ &[_]native_sdk.BridgeCommandPolicy{.{
                .name = command.name,
                .permissions = manifestStringList(command, "permissions"),
                .origins = manifestStringList(command, "origins"),
            }};
        }
        break :policy .{ .enabled = rules.len > 0, .commands = rules, .permissions = manifestStringList(app_manifest, "permissions") };
    };
}

pub fn manifestStringList(comptime value: anytype, comptime field: []const u8) []const []const u8 {
    comptime {
        if (!@hasField(@TypeOf(value), field)) return &.{};
        var strings: []const []const u8 = &.{};
        for (@field(value, field)) |entry| strings = strings ++ &[_][]const u8{entry};
        return strings;
    }
}

fn manifestSingleInstance() bool {
    return if (comptime @hasField(@TypeOf(app_manifest), "single_instance")) app_manifest.single_instance else false;
}

extern fn native_sdk_cef_run_child_process() void;

/// Manifest `single_instance`: claims ownership of the launch's data
/// directory (`data`, resolved by `resolveAppData`) before anything else
/// starts. A later launch hands its working directory and arguments to
/// the owner and exits here, its exit code naming the delivery result.
/// Replay never claims. Only the first call claims, so an entry point may
/// call it before its own startup work and the call in `runWithOptions`
/// is then a no-op.
pub fn enforceSingleInstance(init: std.process.Init, data: *const native_sdk.app_dirs.AppData) void {
    if (comptime std.mem.eql(u8, build_options.platform, "macos") and webEngine() == .chromium) {
        native_sdk_cef_run_child_process();
    }
    if (comptime !manifestSingleInstance()) return;
    const scope = instanceScope(init.environ_map, app_manifest.id, data) orelse return;
    const outcome = native_sdk.single_instance.claimWithVersion(init.io, init.gpa, init.minimal.args, scope, manifestStringField("version")) orelse return;
    switch (outcome) {
        .primary => {},
        .standalone => |reason| std.log.warn("single_instance: {s}; running without instance ownership", .{reason}),
        .secondary => |result| {
            if (result != .delivered) std.debug.print("{s}: {s}\n", .{ app_manifest.name, result.describe() });
            std.process.exit(result.exitCode());
        },
    }
}

/// What a launch claims: nothing under session replay (the journal is the
/// world, and a replay must never hand itself to a running copy), else
/// the data directory it uses — the app by bundle id for the default data
/// directory (also reached through a root at the default location), the
/// canonical root otherwise.
fn instanceScope(environ_map: *const std.process.Environ.Map, bundle_id: []const u8, data: *const native_sdk.app_dirs.AppData) ?native_sdk.single_instance.Scope {
    if (environ_map.get("NATIVE_SDK_SESSION_REPLAY") != null) return null;
    return .of(bundle_id, data);
}

fn menuItem(comptime item: anytype) native_sdk.MenuItem {
    return .{
        .label = if (@hasField(@TypeOf(item), "label")) item.label else "",
        .command = if (@hasField(@TypeOf(item), "command")) item.command else "",
        .key = if (@hasField(@TypeOf(item), "key")) item.key else "",
        .modifiers = shortcutModifiers(item),
        .separator = if (@hasField(@TypeOf(item), "separator")) item.separator else false,
        .enabled = if (@hasField(@TypeOf(item), "enabled")) item.enabled else true,
        .checked = if (@hasField(@TypeOf(item), "checked")) item.checked else false,
    };
}

fn shortcutModifiers(comptime shortcut: anytype) native_sdk.ShortcutModifiers {
    const values = if (@hasField(@TypeOf(shortcut), "modifiers")) shortcut.modifiers else .{};
    var modifiers: native_sdk.ShortcutModifiers = .{};
    inline for (values) |value| {
        const modifier: []const u8 = value;
        if (comptime std.mem.eql(u8, modifier, "primary")) {
            modifiers.primary = true;
        } else if (comptime std.mem.eql(u8, modifier, "command")) {
            modifiers.command = true;
        } else if (comptime std.mem.eql(u8, modifier, "control")) {
            modifiers.control = true;
        } else if (comptime std.mem.eql(u8, modifier, "option") or std.mem.eql(u8, modifier, "alt")) {
            modifiers.option = true;
        } else if (comptime std.mem.eql(u8, modifier, "shift")) {
            modifiers.shift = true;
        } else {
            @compileError("unknown app.zon shortcut modifier");
        }
    }
    return modifiers;
}

pub fn runWithOptions(app: native_sdk.App, options: RunOptions, init: std.process.Init) !void {
    if (options.web_resource) |handler| {
        if (comptime !supportsWebResource()) return error.UnsupportedWebResource;
        try handler.validate();
    }
    if (build_options.debug_overlay) {
        std.debug.print("debug-overlay=true backend={s} web-engine={s} trace={s}\n", .{ build_options.platform, build_options.web_engine, build_options.trace });
    }
    // Session replay never opens a real platform: the journal is the
    // world, and it drives a headless runtime over the null platform.
    if (init.environ_map.get("NATIVE_SDK_SESSION_REPLAY")) |journal_path| {
        return runSessionReplay(app, options, init, journal_path);
    }
    // The one resolution of the app's directories, before ownership and
    // before anything opens a store.
    var own_app_data: native_sdk.app_dirs.AppData = undefined;
    const data = options.app_data orelse data: {
        own_app_data = resolveAppData(init, options.bundle_id, options.app_name);
        break :data &own_app_data;
    };
    enforceSingleInstance(init, data);
    const RecordStoreType = if (comptime manifestDeclaresStore()) native_sdk.RecordStore else void;
    var record_store_value: RecordStoreType = undefined;
    var record_store_open = false;
    var resolved_options = options;
    resolved_options.app_data = data;
    resolved_options.credentials_enabled = manifestDeclaresCredentials();
    var file_roots: [7][]const u8 = undefined;
    var file_root_count: usize = 0;
    if (data.all()) |dirs| {
        file_roots[0..6].* = .{ dirs.config, dirs.cache, dirs.data, dirs.state, dirs.logs, dirs.temp };
        file_root_count = 6;
    }
    if (options.legacy_data_directory) {
        if (data.legacy_data) |directory| {
            file_roots[file_root_count] = directory;
            file_root_count += 1;
        }
    }
    // Fail closed if app-dir resolution is unavailable: a filesystem grant
    // still opens arbitrary paths, while an ungranted app gets no accidental
    // unrestricted fallback merely because HOME/XDG data was malformed.
    resolved_options.file_access = .{
        .roots = file_roots[0..file_root_count],
        .permitted = native_sdk.security.hasPermission(options.security.permissions, native_sdk.security.permission_filesystem),
        .enforce = options.file_access_enforce,
    };
    if (comptime manifestDeclaresStore()) {
        const app_data_dir = data.data orelse return error.StoreDataDirUnavailable;
        try std.Io.Dir.cwd().createDirPath(init.io, app_data_dir);
        record_store_value = try native_sdk.RecordStore.open(std.heap.page_allocator, app_data_dir);
        record_store_open = true;
        resolved_options.record_store = record_store_value.binding();
    }
    defer if (comptime manifestDeclaresStore()) {
        if (record_store_open) record_store_value.deinit();
    };
    const RelationalStoreType = if (comptime manifestDeclaresSqlite()) native_sdk.RelationalStore else void;
    var relational_store_value: RelationalStoreType = undefined;
    var relational_store_open = false;
    if (comptime manifestDeclaresSqlite()) {
        const app_data_dir = data.data orelse return error.SqliteDataDirUnavailable;
        try std.Io.Dir.cwd().createDirPath(init.io, app_data_dir);
        const open_result = try native_sdk.RelationalStore.openMigrated(std.heap.page_allocator, app_data_dir, options.relational_migrations);
        switch (open_result.outcome) {
            .ok => relational_store_value = open_result.database.?,
            .migrate_failed => return error.SqliteMigrationFailed,
            .version_unknown => return error.SqliteVersionUnknown,
        }
        relational_store_open = true;
        resolved_options.relational_store = relational_store_value.binding();
    }
    defer if (comptime manifestDeclaresSqlite()) {
        if (relational_store_open) relational_store_value.deinit();
    };
    if (comptime std.mem.eql(u8, build_options.platform, "macos")) {
        try runMacos(app, resolved_options, init);
    } else if (comptime std.mem.eql(u8, build_options.platform, "linux")) {
        try runLinux(app, resolved_options, init);
    } else if (comptime std.mem.eql(u8, build_options.platform, "windows")) {
        try runWindows(app, resolved_options, init);
    } else {
        try runNull(app, resolved_options, init);
    }
}

pub fn supportsWebResource() bool {
    return webLayerEnabled() and webEngine() == .system and
        (std.mem.eql(u8, build_options.platform, "macos") or std.mem.eql(u8, build_options.platform, "linux") or
            std.mem.eql(u8, build_options.platform, "windows"));
}

fn runNull(app: native_sdk.App, options: RunOptions, init: std.process.Init) !void {
    var buffers: StateBuffers = .{};
    var app_info = options.appInfo(&buffers);
    const store = buffers.prepare(init.io, options.app_data.?.state, &app_info);
    const session_recorder = setupSessionRecorder(init, app_info, app.recording_policy, app.blob_policy);
    // Heap wrapper, latch-gated free: worker threads hold this address
    // as the channel wake context and an abandoned wake call may
    // dereference it after this frame unwinds (see
    // `NullPlatform.createWithOptions`/`destroy`).
    const null_platform = try native_sdk.NullPlatform.createWithOptions(.{}, webEngine(), app_info);
    defer null_platform.destroy();
    var trace_sink = StdoutTraceSink{};
    var log_buffers: native_sdk.debug.LogPathBuffers = .{};
    const log_setup = native_sdk.debug.setupLoggingIn(init.io, init.environ_map, options.app_data.?.logs, &log_buffers) catch null;
    if (log_setup) |setup| native_sdk.debug.installPanicCapture(init.io, setup.paths);
    var file_trace_sink: native_sdk.debug.FileTraceSink = undefined;
    var fanout_sinks: [2]native_sdk.trace.Sink = undefined;
    var fanout_sink: native_sdk.debug.FanoutTraceSink = undefined;
    var runtime_trace_sink = trace_sink.sink();
    if (log_setup) |setup| {
        file_trace_sink = native_sdk.debug.FileTraceSink.init(init.io, setup.paths.log_dir, setup.paths.log_file, setup.format);
        fanout_sinks = .{ trace_sink.sink(), file_trace_sink.sink() };
        fanout_sink = .{ .sinks = &fanout_sinks };
        runtime_trace_sink = fanout_sink.sink();
    }
    // Declared before the runtime, so it closes after the runtime's last record.
    defer if (log_setup != null) file_trace_sink.deinit();
    var filtered_trace_sink: FilteredTraceSink = .{ .child = runtime_trace_sink };
    runtime_trace_sink = filtered_trace_sink.sink();
    var shortcut_storage: ShortcutStorage = .{};
    const shortcuts = options.resolvedShortcuts(&shortcut_storage);
    var menu_storage: MenuStorage = .{};
    const menus = options.resolvedMenus(&menu_storage);
    var command_storage: CommandStorage = .{};
    const commands = options.resolvedCommands(&command_storage);
    // The Runtime is over a megabyte, too large to keep on the main
    // thread's stack, so construct it on the heap.
    const runtime = try std.heap.page_allocator.create(native_sdk.Runtime);
    defer std.heap.page_allocator.destroy(runtime);
    // Fonts registered at startup and media-surface texture buffers
    // adopted during the run are heap-owned by the runtime; return them
    // (and disarm the producer wake bindings) before the runtime
    // storage itself goes.
    defer runtime.deinit();
    native_sdk.Runtime.initAt(runtime, .{
        .platform = null_platform.platform(),
        .max_image_pixel_bytes = manifestImagePixelBudget(),
        .trace_sink = runtime_trace_sink,
        .log_path = if (log_setup) |setup| setup.paths.log_file else null,
        .bridge = options.bridge,
        .builtin_bridge = options.builtin_bridge,
        .js_window_api = options.js_window_api,
        .web_layer = webLayerEnabled(),
        .gpu_surface_frame_diagnostics = false,
        .security = options.security,
        .commands = commands,
        .menus = menus,
        .shortcuts = shortcuts,
        .automation = if (build_options.automation) native_sdk.automation.Server.init(init.io, ".zig-cache/native-sdk-automation", app_info.resolvedWindowTitle()) else null,
        .window_state_store = store,
        .record_store = options.record_store,
        .relational_store = options.relational_store,
        .credentials_enabled = options.credentials_enabled,
        .file_access = options.file_access,
        .environ = init.minimal.environ,
        .session_recorder = session_recorder,
    });

    buffers.traceFailures(runtime);
    try runtime.run(app);
    finishSessionRecorder(session_recorder);
}

fn runDesktop(runtime: *native_sdk.Runtime, app: native_sdk.App, host: *anyopaque, handler: ?WebResource) !void {
    if (comptime supportsWebResource()) {
        if (handler) |resource| {
            var binding: web_resource.Binding = undefined;
            binding.install(host, runtime, resource);
            defer binding.uninstall();
            return runtime.run(app);
        }
    }
    return runtime.run(app);
}

fn runMacos(app: native_sdk.App, options: RunOptions, init: std.process.Init) !void {
    // Launch-to-glass laps (NATIVE_SDK_WINDOW_TIMING): runner entry is the
    // first in-process stamp — spawn-to-here is exec + dyld + zig init.
    native_sdk.runtime.launch_timing.lap("runner_main");
    var buffers: StateBuffers = .{};
    var app_info = options.appInfo(&buffers);
    configureUpdates(&app_info, init.environ_map);
    const store = buffers.prepare(init.io, options.app_data.?.state, &app_info);
    const session_recorder = setupSessionRecorder(init, app_info, app.recording_policy, app.blob_policy);
    // Heap wrapper, latch-gated free: worker threads hold this address
    // as the channel wake context and an abandoned wake call may
    // dereference it after this frame unwinds (see
    // `MacPlatform.createWithOptions`/`destroy`).
    const mac_platform = try native_sdk.platform.macos.MacPlatform.createWithOptions(native_sdk.geometry.SizeF.init(720, 480), webEngine(), app_info);
    defer mac_platform.destroy();
    native_sdk.runtime.launch_timing.lap("host_ready");
    var trace_sink = StdoutTraceSink{};
    var log_buffers: native_sdk.debug.LogPathBuffers = .{};
    const log_setup = native_sdk.debug.setupLoggingIn(init.io, init.environ_map, options.app_data.?.logs, &log_buffers) catch null;
    if (log_setup) |setup| native_sdk.debug.installPanicCapture(init.io, setup.paths);
    var file_trace_sink: native_sdk.debug.FileTraceSink = undefined;
    var fanout_sinks: [2]native_sdk.trace.Sink = undefined;
    var fanout_sink: native_sdk.debug.FanoutTraceSink = undefined;
    var runtime_trace_sink = trace_sink.sink();
    if (log_setup) |setup| {
        file_trace_sink = native_sdk.debug.FileTraceSink.init(init.io, setup.paths.log_dir, setup.paths.log_file, setup.format);
        fanout_sinks = .{ trace_sink.sink(), file_trace_sink.sink() };
        fanout_sink = .{ .sinks = &fanout_sinks };
        runtime_trace_sink = fanout_sink.sink();
    }
    // Declared before the runtime, so it closes after the runtime's last record.
    defer if (log_setup != null) file_trace_sink.deinit();
    var filtered_trace_sink: FilteredTraceSink = .{ .child = runtime_trace_sink };
    runtime_trace_sink = filtered_trace_sink.sink();
    var shortcut_storage: ShortcutStorage = .{};
    const shortcuts = options.resolvedShortcuts(&shortcut_storage);
    var menu_storage: MenuStorage = .{};
    const menus = options.resolvedMenus(&menu_storage);
    var command_storage: CommandStorage = .{};
    const commands = options.resolvedCommands(&command_storage);
    // The Runtime is over a megabyte, too large to keep on the main
    // thread's stack, so construct it on the heap.
    const runtime = try std.heap.page_allocator.create(native_sdk.Runtime);
    defer std.heap.page_allocator.destroy(runtime);
    // Fonts registered at startup and media-surface texture buffers
    // adopted during the run are heap-owned by the runtime; return them
    // (and disarm the producer wake bindings) before the runtime
    // storage itself goes.
    defer runtime.deinit();
    native_sdk.Runtime.initAt(runtime, .{
        .platform = mac_platform.platform(),
        .max_image_pixel_bytes = manifestImagePixelBudget(),
        .trace_sink = runtime_trace_sink,
        .log_path = if (log_setup) |setup| setup.paths.log_file else null,
        .bridge = options.bridge,
        .builtin_bridge = options.builtin_bridge,
        .js_window_api = options.js_window_api,
        .web_layer = webLayerEnabled(),
        .gpu_surface_frame_diagnostics = false,
        .security = options.security,
        .commands = commands,
        .menus = menus,
        .shortcuts = shortcuts,
        .automation = if (build_options.automation) native_sdk.automation.Server.init(init.io, ".zig-cache/native-sdk-automation", app_info.resolvedWindowTitle()) else null,
        .window_state_store = store,
        .record_store = options.record_store,
        .relational_store = options.relational_store,
        .credentials_enabled = options.credentials_enabled,
        .file_access = options.file_access,
        .environ = init.minimal.environ,
        .session_recorder = session_recorder,
    });
    native_sdk.runtime.launch_timing.lap("runtime_ready");

    buffers.traceFailures(runtime);
    try runDesktop(runtime, app, mac_platform.host, options.web_resource);
    finishSessionRecorder(session_recorder);
}

fn runLinux(app: native_sdk.App, options: RunOptions, init: std.process.Init) !void {
    var buffers: StateBuffers = .{};
    var app_info = options.appInfo(&buffers);
    configureUpdates(&app_info, init.environ_map);
    const store = buffers.prepare(init.io, options.app_data.?.state, &app_info);
    const session_recorder = setupSessionRecorder(init, app_info, app.recording_policy, app.blob_policy);
    // Heap wrapper, latch-gated free: worker threads hold this address
    // as the channel wake context and an abandoned wake call may
    // dereference it after this frame unwinds (see
    // `LinuxPlatform.createWithOptions`/`destroy`).
    const linux_platform = try native_sdk.platform.linux.LinuxPlatform.createWithOptions(native_sdk.geometry.SizeF.init(720, 480), webEngine(), app_info);
    defer linux_platform.destroy();
    var trace_sink = StdoutTraceSink{};
    var log_buffers: native_sdk.debug.LogPathBuffers = .{};
    const log_setup = native_sdk.debug.setupLoggingIn(init.io, init.environ_map, options.app_data.?.logs, &log_buffers) catch null;
    if (log_setup) |setup| native_sdk.debug.installPanicCapture(init.io, setup.paths);
    var file_trace_sink: native_sdk.debug.FileTraceSink = undefined;
    var fanout_sinks: [2]native_sdk.trace.Sink = undefined;
    var fanout_sink: native_sdk.debug.FanoutTraceSink = undefined;
    var runtime_trace_sink = trace_sink.sink();
    if (log_setup) |setup| {
        file_trace_sink = native_sdk.debug.FileTraceSink.init(init.io, setup.paths.log_dir, setup.paths.log_file, setup.format);
        fanout_sinks = .{ trace_sink.sink(), file_trace_sink.sink() };
        fanout_sink = .{ .sinks = &fanout_sinks };
        runtime_trace_sink = fanout_sink.sink();
    }
    // Declared before the runtime, so it closes after the runtime's last record.
    defer if (log_setup != null) file_trace_sink.deinit();
    var filtered_trace_sink: FilteredTraceSink = .{ .child = runtime_trace_sink };
    runtime_trace_sink = filtered_trace_sink.sink();
    var shortcut_storage: ShortcutStorage = .{};
    const shortcuts = options.resolvedShortcuts(&shortcut_storage);
    var menu_storage: MenuStorage = .{};
    const menus = options.resolvedMenus(&menu_storage);
    var command_storage: CommandStorage = .{};
    const commands = options.resolvedCommands(&command_storage);
    // The Runtime is over a megabyte, too large to keep on the main
    // thread's stack, so construct it on the heap.
    const runtime = try std.heap.page_allocator.create(native_sdk.Runtime);
    defer std.heap.page_allocator.destroy(runtime);
    // Fonts registered at startup and media-surface texture buffers
    // adopted during the run are heap-owned by the runtime; return them
    // (and disarm the producer wake bindings) before the runtime
    // storage itself goes.
    defer runtime.deinit();
    native_sdk.Runtime.initAt(runtime, .{
        .platform = linux_platform.platform(),
        .max_image_pixel_bytes = manifestImagePixelBudget(),
        .trace_sink = runtime_trace_sink,
        .log_path = if (log_setup) |setup| setup.paths.log_file else null,
        .bridge = options.bridge,
        .builtin_bridge = options.builtin_bridge,
        .js_window_api = options.js_window_api,
        .web_layer = webLayerEnabled(),
        .gpu_surface_frame_diagnostics = false,
        .security = options.security,
        .commands = commands,
        .menus = menus,
        .shortcuts = shortcuts,
        .automation = if (build_options.automation) native_sdk.automation.Server.init(init.io, ".zig-cache/native-sdk-automation", app_info.resolvedWindowTitle()) else null,
        .window_state_store = store,
        .record_store = options.record_store,
        .relational_store = options.relational_store,
        .credentials_enabled = options.credentials_enabled,
        .file_access = options.file_access,
        .environ = init.minimal.environ,
        .session_recorder = session_recorder,
    });

    buffers.traceFailures(runtime);
    try runDesktop(runtime, app, linux_platform.host, options.web_resource);
    finishSessionRecorder(session_recorder);
}

/// Points the app-driven updater at this installation (see
/// `updater.configureApp`).
fn configureUpdates(app_info: *native_sdk.platform.AppInfo, environ_map: *std.process.Environ.Map) void {
    const host: native_sdk.updater.Host = comptime if (std.mem.eql(u8, build_options.platform, "windows"))
        .windows
    else if (std.mem.eql(u8, build_options.platform, "macos"))
        .macos_appkit
    else if (std.mem.eql(u8, build_options.platform, "linux"))
        .linux
    else
        .other;
    native_sdk.updater.configureApp(host, app_info, environ_map);
}

fn runWindows(app: native_sdk.App, options: RunOptions, init: std.process.Init) !void {
    var buffers: StateBuffers = .{};
    var app_info = options.appInfo(&buffers);
    configureUpdates(&app_info, init.environ_map);
    const store = buffers.prepare(init.io, options.app_data.?.state, &app_info);
    const session_recorder = setupSessionRecorder(init, app_info, app.recording_policy, app.blob_policy);
    // Heap wrapper, latch-gated free: worker threads hold this address
    // as the channel wake context and an abandoned wake call may
    // dereference it after this frame unwinds (see
    // `WindowsPlatform.createWithOptions`/`destroy`).
    const windows_platform = try native_sdk.platform.windows.WindowsPlatform.createWithOptions(native_sdk.geometry.SizeF.init(720, 480), webEngine(), app_info);
    defer windows_platform.destroy();
    var trace_sink = StdoutTraceSink{};
    var log_buffers: native_sdk.debug.LogPathBuffers = .{};
    const log_setup = native_sdk.debug.setupLoggingIn(init.io, init.environ_map, options.app_data.?.logs, &log_buffers) catch null;
    if (log_setup) |setup| native_sdk.debug.installPanicCapture(init.io, setup.paths);
    var file_trace_sink: native_sdk.debug.FileTraceSink = undefined;
    var fanout_sinks: [2]native_sdk.trace.Sink = undefined;
    var fanout_sink: native_sdk.debug.FanoutTraceSink = undefined;
    var runtime_trace_sink = trace_sink.sink();
    if (log_setup) |setup| {
        file_trace_sink = native_sdk.debug.FileTraceSink.init(init.io, setup.paths.log_dir, setup.paths.log_file, setup.format);
        fanout_sinks = .{ trace_sink.sink(), file_trace_sink.sink() };
        fanout_sink = .{ .sinks = &fanout_sinks };
        runtime_trace_sink = fanout_sink.sink();
    }
    // Declared before the runtime, so it closes after the runtime's last record.
    defer if (log_setup != null) file_trace_sink.deinit();
    var filtered_trace_sink: FilteredTraceSink = .{ .child = runtime_trace_sink };
    runtime_trace_sink = filtered_trace_sink.sink();
    var shortcut_storage: ShortcutStorage = .{};
    const shortcuts = options.resolvedShortcuts(&shortcut_storage);
    var menu_storage: MenuStorage = .{};
    const menus = options.resolvedMenus(&menu_storage);
    var command_storage: CommandStorage = .{};
    const commands = options.resolvedCommands(&command_storage);
    // The Runtime is over a megabyte, too large to keep on the main
    // thread's stack, so construct it on the heap.
    const runtime = try std.heap.page_allocator.create(native_sdk.Runtime);
    defer std.heap.page_allocator.destroy(runtime);
    // Fonts registered at startup and media-surface texture buffers
    // adopted during the run are heap-owned by the runtime; return them
    // (and disarm the producer wake bindings) before the runtime
    // storage itself goes.
    defer runtime.deinit();
    native_sdk.Runtime.initAt(runtime, .{
        .platform = windows_platform.platform(),
        .max_image_pixel_bytes = manifestImagePixelBudget(),
        .trace_sink = runtime_trace_sink,
        .log_path = if (log_setup) |setup| setup.paths.log_file else null,
        .bridge = options.bridge,
        .builtin_bridge = options.builtin_bridge,
        .js_window_api = options.js_window_api,
        .web_layer = webLayerEnabled(),
        .gpu_surface_frame_diagnostics = false,
        .security = options.security,
        .commands = commands,
        .menus = menus,
        .shortcuts = shortcuts,
        .automation = if (build_options.automation) native_sdk.automation.Server.init(init.io, ".zig-cache/native-sdk-automation", app_info.resolvedWindowTitle()) else null,
        .window_state_store = store,
        .record_store = options.record_store,
        .relational_store = options.relational_store,
        .credentials_enabled = options.credentials_enabled,
        .file_access = options.file_access,
        .environ = init.minimal.environ,
        .session_recorder = session_recorder,
    });

    buffers.traceFailures(runtime);
    try runDesktop(runtime, app, windows_platform.host, options.web_resource);
    finishSessionRecorder(session_recorder);
}

// ------------------------------------------------- session record/replay

/// Positional file sink behind the session recorder. Process-lifetime:
/// allocated once at launch and never freed (the recorder outlives every
/// dispatch).
const SessionRecordContext = struct {
    io: std.Io,
    file: std.Io.File,
    offset: u64 = 0,

    fn sink(self: *SessionRecordContext) native_sdk.runtime.SessionRecorderSink {
        return .{ .context = self, .write_fn = write };
    }

    fn write(context: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *SessionRecordContext = @ptrCast(@alignCast(context));
        try self.file.writePositionalAll(self.io, bytes, self.offset);
        self.offset += bytes.len;
    }
};

/// The blob directory beside a session journal: `blobs/` in the
/// journal's directory — large effect payloads (an image load's source
/// bytes) live there content-addressed, referenced from journal
/// records by hash + length (see session_blobs.zig).
fn sessionBlobStore(io: std.Io, journal_path: []const u8, policy: ?*const fn ([]const u8, []u8) usize) ?*native_sdk.runtime.SessionBlobDirStore {
    var dir_buffer: [1024]u8 = undefined;
    const parent = std.fs.path.dirname(journal_path) orelse ".";
    const blob_dir = std.fmt.bufPrint(&dir_buffer, "{s}/blobs", .{parent}) catch return null;
    const store = std.heap.page_allocator.create(native_sdk.runtime.SessionBlobDirStore) catch return null;
    store.* = native_sdk.runtime.SessionBlobDirStore.initWithPolicy(io, blob_dir, policy) catch {
        std.heap.page_allocator.destroy(store);
        return null;
    };
    return store;
}

/// `NATIVE_SDK_SESSION_RECORD=<path>`: create the journal file and a
/// recorder that streams the session into it from the very first
/// dispatched event (init determinism needs init-time effect results).
/// Failures disable recording loudly and never block the app.
fn setupSessionRecorder(init: std.process.Init, app_info: native_sdk.AppInfo, policy: ?*const fn ([]const u8, []u8) usize, blob_policy: ?*const fn ([]const u8, []u8) usize) ?*native_sdk.runtime.SessionRecorder {
    const path = init.environ_map.get("NATIVE_SDK_SESSION_RECORD") orelse return null;
    const file = std.Io.Dir.cwd().createFile(init.io, path, .{ .truncate = true }) catch |err| {
        std.debug.print("session recording disabled: cannot create {s}: {s}\n", .{ path, @errorName(err) });
        return null;
    };
    const context = std.heap.page_allocator.create(SessionRecordContext) catch return null;
    context.* = .{ .io = init.io, .file = file };
    const recorder = std.heap.page_allocator.create(native_sdk.runtime.SessionRecorder) catch return null;
    recorder.* = native_sdk.runtime.SessionRecorder.init(context.sink());
    recorder.recording_policy = policy;
    if (sessionBlobStore(init.io, path, blob_policy)) |store| recorder.blob_sink = store.sink();
    recorder.begin(native_sdk.runtime.sessionHeaderNow(
        native_sdk.runtime.sessionPlatformName(),
        app_info.app_name,
        app_info.main_window.default_frame.width,
        app_info.main_window.default_frame.height,
    ));
    std.debug.print("session recording to {s}\n", .{path});
    return recorder;
}

/// Seal the journal on clean exit. A crashed or killed app leaves no
/// end record, and replay refuses the file as truncated — honest by
/// construction.
fn finishSessionRecorder(recorder: ?*native_sdk.runtime.SessionRecorder) void {
    const active = recorder orelse return;
    active.finish();
    if (!active.failed) {
        std.debug.print("session journal sealed: {d} events, {d} effect results, {d} checkpoints, {d} screenshots, {d} bytes\n", .{
            active.event_count,
            active.effect_count,
            active.checkpoint_count,
            active.screenshot_count,
            active.bytes_written,
        });
    }
}

/// `NATIVE_SDK_SESSION_REPLAY=<path>`: replay the journal headlessly
/// (null platform — no windows, no timers, no effects; the journal is
/// the world), verify fingerprint and screenshot checkpoints unless
/// `NATIVE_SDK_SESSION_VERIFY=0`, print the report, and exit non-zero
/// on any mismatch.
fn runSessionReplay(app: native_sdk.App, options: RunOptions, init: std.process.Init, journal_path: []const u8) !void {
    const journal_bytes = readSessionJournal(init.io, journal_path) catch |err| {
        std.debug.print("session replay: cannot read {s}: {s}\n", .{ journal_path, @errorName(err) });
        return err;
    };

    var buffers: StateBuffers = .{};
    const app_info = options.appInfo(&buffers);
    // Heap wrapper, latch-gated free: worker threads hold this address
    // as the channel wake context and an abandoned wake call may
    // dereference it after this frame unwinds (see
    // `NullPlatform.createWithOptions`/`destroy`).
    const null_platform = try native_sdk.NullPlatform.createWithOptions(.{}, webEngine(), app_info);
    defer null_platform.destroy();
    null_platform.gpu_surfaces = true;
    var replay_platform = null_platform.platform();
    // Same-platform replay must mirror the RECORDING host's rendering
    // capabilities, or pixel checkpoints catch the honest difference:
    // - text measures through the SAME host seam (macOS: CoreText + the
    //   bundled faces) — engine fallback metrics differ by fractions of
    //   a pixel;
    // - native scroll drivers exist (macOS overlay scrollers), so the
    //   engine's drawn scrollbar stands down exactly like it did live.
    if (comptime std.mem.eql(u8, build_options.platform, "macos")) {
        native_sdk.platform.macos.installHeadlessTextServices(&replay_platform.services);
        null_platform.gpu_surface_scroll_drivers = true;
    }
    // Replayed image loads decode too: successful `.image` records feed
    // their journaled blob-store bytes back through decode+register, so
    // the codec must be the recording host's own or every replayed load
    // (and every replayed screenshot with an image in it) drops its
    // pixels. Journaled bytes stay the only input — the codec is a pure
    // bytes-to-pixels call and the network stays absent.
    native_sdk.platform.installHeadlessImageCodec(build_options.platform, null_platform, &replay_platform.services);
    const runtime = try std.heap.page_allocator.create(native_sdk.Runtime);
    defer std.heap.page_allocator.destroy(runtime);
    // Fonts registered at startup and media-surface texture buffers
    // adopted during the run are heap-owned by the runtime; return them
    // (and disarm the producer wake bindings) before the runtime
    // storage itself goes.
    defer runtime.deinit();
    var shortcut_storage: ShortcutStorage = .{};
    const shortcuts = options.resolvedShortcuts(&shortcut_storage);
    var menu_storage: MenuStorage = .{};
    const menus = options.resolvedMenus(&menu_storage);
    var command_storage: CommandStorage = .{};
    const commands = options.resolvedCommands(&command_storage);
    // Bridge policy and security must match what the recording ran
    // under (they gate replayed bridge_message dispatch); automation,
    // window-state restore, and tracing stay off — replay consumes only
    // the journal and restores nothing.
    native_sdk.Runtime.initAt(runtime, .{
        .platform = replay_platform,
        .max_image_pixel_bytes = manifestImagePixelBudget(),
        .bridge = options.bridge,
        .builtin_bridge = options.builtin_bridge,
        .js_window_api = options.js_window_api,
        .web_layer = webLayerEnabled(),
        .security = options.security,
        .commands = commands,
        .menus = menus,
        .shortcuts = shortcuts,
    });

    const verify = if (init.environ_map.get("NATIVE_SDK_SESSION_VERIFY")) |value|
        !std.mem.eql(u8, value, "0")
    else
        true;
    const blob_store = sessionBlobStore(init.io, journal_path, app.blob_policy);
    const report = native_sdk.runtime.replaySession(runtime, app, journal_bytes, .{
        .verify = verify,
        .blobs = if (blob_store) |store| store.source() else null,
    }) catch |err| {
        switch (err) {
            error.JournalBadMagic,
            error.JournalFormatMismatch,
            error.JournalTruncated,
            error.JournalCorrupt,
            error.JournalRecordOverBudget,
            error.JournalMissingHeader,
            error.JournalCountMismatch,
            => std.debug.print("session replay refused {s}: {s}\n", .{ journal_path, native_sdk.runtime.session_journal.describeError(@errorCast(err)) }),
            else => {},
        }
        return err;
    };
    std.debug.print("session replay: {d} events, {d} effect results fed ({d} regenerated), {d} fingerprint checkpoints, {d} screenshot marks\n", .{
        report.events_replayed,
        report.effects_fed,
        report.effects_skipped,
        report.checkpoints_verified,
        report.screenshots_verified,
    });
    if (!report.ok()) {
        const detail_count: usize = @intCast(@min(report.mismatch_count, report.mismatches.len));
        for (report.mismatches[0..detail_count]) |mismatch| {
            std.debug.print("session replay mismatch: {s} after event {d} (frame {d}): recorded {x} vs replayed {x}\n", .{
                @tagName(mismatch.kind),
                mismatch.event_ordinal,
                mismatch.frame_index,
                mismatch.expected,
                mismatch.actual,
            });
        }
        std.debug.print("session replay FAILED verification: {d} mismatching checkpoint(s)\n", .{report.mismatch_count});
        return error.SessionReplayMismatch;
    }
    std.debug.print("session replay verified: deterministic\n", .{});
}

fn readSessionJournal(io: std.Io, path: []const u8) ![]const u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var read_buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buffer);
    return reader.interface.allocRemaining(
        std.heap.page_allocator,
        .limited(native_sdk.runtime.max_session_journal_bytes),
    );
}

fn shouldTrace(record: native_sdk.trace.Record) bool {
    if (comptime std.mem.eql(u8, build_options.trace, "off")) return false;
    if (comptime std.mem.eql(u8, build_options.trace, "all")) return true;
    if (comptime std.mem.eql(u8, build_options.trace, "events")) {
        return std.mem.eql(u8, record.name, "runtime.event") or
            std.mem.eql(u8, record.name, "window.state.load_failed") or
            std.mem.eql(u8, record.name, "notification.rejected") or
            std.mem.eql(u8, record.name, "notification.failed") or
            std.mem.eql(u8, record.name, "update.check_failed") or
            // One line per launch: the WebView engine and version, which
            // bug reports need from the default log.
            std.mem.eql(u8, record.name, "webview.engine");
    }
    return std.mem.indexOf(u8, record.name, build_options.trace) != null;
}

fn webEngine() native_sdk.WebEngine {
    if (comptime std.mem.eql(u8, build_options.web_engine, "chromium")) return .chromium;
    return .system;
}

test "RunOptions resolves manifest commands menus and shortcuts" {
    const options: RunOptions = .{
        .app_name = "runner-fixture",
        .bundle_id = "dev.native_sdk.runner_fixture",
    };
    var info_buffers: StateBuffers = .{};
    const app_info = options.appInfo(&info_buffers);
    try std.testing.expectEqualStrings("beta", app_info.update_channels[1]);
    try std.testing.expectEqualStrings("https://example.com/releases/{channel}/{target}/native-update.json", app_info.update_feed_url);
    try std.testing.expectEqualStrings("11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=,wFDFY3pE+oYp//PMzOIwDLNipj2Z2V/FQUUmb0MyRFo=", app_info.update_public_key);
    try std.testing.expect(app_info.update_check_on_start);
    try std.testing.expectEqual(native_sdk.platform.UpdateMode.app, app_info.update_mode);

    var command_storage: CommandStorage = .{};
    const commands = options.resolvedCommands(&command_storage);
    try std.testing.expectEqual(@as(usize, 2), commands.len);
    try std.testing.expectEqualStrings("app.refresh", commands[0].id);
    try std.testing.expectEqualStrings("Refresh", commands[0].title);
    try std.testing.expect(!commands[0].enabled);
    try std.testing.expect(commands[0].checked);
    try std.testing.expectEqualStrings("app.defaults", commands[1].id);
    try std.testing.expectEqualStrings("", commands[1].title);
    try std.testing.expect(commands[1].enabled);
    try std.testing.expect(!commands[1].checked);

    var menu_storage: MenuStorage = .{};
    const menus = options.resolvedMenus(&menu_storage);
    try std.testing.expectEqual(@as(usize, 2), menus.len);
    try std.testing.expectEqualStrings("View", menus[0].title);
    try std.testing.expectEqual(@as(usize, 3), menus[0].items.len);
    try std.testing.expectEqualStrings("Refresh", menus[0].items[0].label);
    try std.testing.expectEqualStrings("app.refresh", menus[0].items[0].command);
    try std.testing.expectEqualStrings("r", menus[0].items[0].key);
    try std.testing.expect(menus[0].items[0].modifiers.option);
    try std.testing.expect(menus[0].items[0].modifiers.shift);
    try std.testing.expect(!menus[0].items[0].enabled);
    try std.testing.expect(menus[0].items[0].checked);
    try std.testing.expect(menus[0].items[1].separator);
    try std.testing.expectEqualStrings("Defaults", menus[0].items[2].label);
    try std.testing.expect(menus[0].items[2].enabled);
    try std.testing.expect(!menus[0].items[2].checked);
    try std.testing.expectEqualStrings("Help", menus[1].title);
    try std.testing.expectEqual(@as(usize, 0), menus[1].items.len);

    var shortcut_storage: ShortcutStorage = .{};
    const shortcuts = options.resolvedShortcuts(&shortcut_storage);
    try std.testing.expectEqual(@as(usize, 1), shortcuts.len);
    try std.testing.expectEqualStrings("app.refresh", shortcuts[0].id);
    try std.testing.expectEqualStrings("r", shortcuts[0].key);
    try std.testing.expect(shortcuts[0].modifiers.primary);
}

test "RunOptions explicit command menu and shortcut slices override manifest values" {
    const override_commands = [_]native_sdk.Command{
        .{ .id = "override.command", .title = "Override Command" },
    };
    const override_items = [_]native_sdk.MenuItem{
        .{ .label = "Override Item", .command = "override.command" },
    };
    const override_menus = [_]native_sdk.Menu{
        .{ .title = "Override Menu", .items = &override_items },
    };
    const override_shortcuts = [_]native_sdk.Shortcut{
        .{ .id = "override.command", .key = "o", .modifiers = .{ .primary = true } },
    };
    const options: RunOptions = .{
        .app_name = "runner-fixture",
        .bundle_id = "dev.native_sdk.runner_fixture",
        .commands = &override_commands,
        .menus = &override_menus,
        .shortcuts = &override_shortcuts,
    };

    var command_storage: CommandStorage = .{};
    const commands = options.resolvedCommands(&command_storage);
    try std.testing.expectEqual(@as(usize, 1), commands.len);
    try std.testing.expectEqualStrings("override.command", commands[0].id);

    var menu_storage: MenuStorage = .{};
    const menus = options.resolvedMenus(&menu_storage);
    try std.testing.expectEqual(@as(usize, 1), menus.len);
    try std.testing.expectEqualStrings("Override Menu", menus[0].title);

    var shortcut_storage: ShortcutStorage = .{};
    const shortcuts = options.resolvedShortcuts(&shortcut_storage);
    try std.testing.expectEqual(@as(usize, 1), shortcuts.len);
    try std.testing.expectEqualStrings("override.command", shortcuts[0].id);

    const empty_options: RunOptions = .{
        .app_name = "runner-fixture",
        .bundle_id = "dev.native_sdk.runner_fixture",
        .commands = &.{},
        .menus = &.{},
        .shortcuts = &.{},
    };
    try std.testing.expectEqual(@as(usize, 0), empty_options.resolvedCommands(&command_storage).len);
    try std.testing.expectEqual(@as(usize, 0), empty_options.resolvedMenus(&menu_storage).len);
    try std.testing.expectEqual(@as(usize, 0), empty_options.resolvedShortcuts(&shortcut_storage).len);
}

const StateBuffers = native_sdk.window_state.Startup;

test "runner inspection capability follows the app build mode and explicit override" {
    var buffers: StateBuffers = .{};
    const info = (RunOptions{ .app_name = "inspection-test", .bundle_id = "dev.native_sdk.inspection_test" }).appInfo(&buffers);
    if (comptime @hasDecl(build_options, "webview_inspection_expected")) {
        try std.testing.expectEqual(build_options.webview_inspection_expected, info.webview_inspection);
    }
    // Direct embedding stays default-deny, including inside Debug builds.
    try std.testing.expect(!(native_sdk.AppInfo{}).webview_inspection);
}

test "a launch claims its data directory, and session replay never claims" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const default_data: native_sdk.app_dirs.AppData = .{};
    const override_data: native_sdk.app_dirs.AppData = .{ .source = .flag, .root = "/profiles/one" };
    try std.testing.expectEqualDeep(native_sdk.single_instance.Scope{ .app = "dev.example.app" }, instanceScope(&env, "dev.example.app", &default_data).?);
    try std.testing.expectEqualDeep(native_sdk.single_instance.Scope{ .root = "/profiles/one" }, instanceScope(&env, "dev.example.app", &override_data).?);
    // A root at the default location uses the default data directory.
    const at_default: native_sdk.app_dirs.AppData = .{ .source = .env, .root = "/home/a/.local/share", .data_is_default = true };
    try std.testing.expectEqualDeep(native_sdk.single_instance.Scope{ .app = "dev.example.app" }, instanceScope(&env, "dev.example.app", &at_default).?);
    try env.put("NATIVE_SDK_SESSION_REPLAY", "journal.jsonl");
    try std.testing.expect(instanceScope(&env, "dev.example.app", &default_data) == null);
    try std.testing.expect(instanceScope(&env, "dev.example.app", &override_data) == null);
}

test "shared desktop defaults reach AppInfo, runtime authorization and the web source" {
    const options = manifestDefaults();
    var buffers: StateBuffers = .{};
    const info = options.appInfo(&buffers);
    try std.testing.expectEqualStrings("runner-fixture", info.app_name);
    try std.testing.expectEqualStrings("Runner Fixture", info.window_title);
    try std.testing.expectEqualStrings("dev.native_sdk.runner_fixture", info.bundle_id);
    const icon = native_sdk.canvas.app_icon.windowIcon;
    try std.testing.expectEqualStrings("", icon(&.{ "x.png", "x.ico" }, .windows));
    try std.testing.expectEqualStrings("mac.icns", icon(&.{ "x.ico", "one.png", "mac.icns" }, .macos));
    try std.testing.expectEqualStrings("one.png", icon(&.{ "mac.icns", "x.ico", "one.png", "two.png" }, .linux));
    try std.testing.expectEqualStrings(switch (@import("builtin").os.tag) {
        .windows => "",
        .macos => "only-mac.icns",
        else => "source.SVG",
    }, info.icon_path);
    try std.testing.expect(options.credentials_enabled);
    try std.testing.expectEqualStrings("credentials", options.security.permissions[1]);
    const source = options.frontendSource().asset_options.?;
    try std.testing.expectEqualStrings("web/prod", source.root_path);
    try std.testing.expectEqualStrings("start.html", source.entry);
    try std.testing.expect(!source.spa_fallback);
    const browser = options.security.webView("browser").?;
    try std.testing.expectEqualStrings("*", browser.allowed_origins[0]);
    try std.testing.expectEqual(.deny, browser.permissions.camera.?);
    try std.testing.expect(browser.permissions.microphone == null);
    try std.testing.expect(options.security.webView("docs").?.permissions.camera == null);
    try std.testing.expect(options.security.webView("main") == null);
    try std.testing.expectEqualStrings("https://ui.example.org", options.security.navigation.allowed_origins[1]);
    try std.testing.expectEqual(2, options.security.navigation.allowed_origins.len);
    const harness = try native_sdk.runtime.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    harness.runtime.options.security = options.security;
    harness.runtime.options.builtin_bridge = options.builtin_bridge;
    var state: u8 = 0;
    const app: native_sdk.App = .{ .context = &state, .name = info.app_name, .source = options.frontendSource() };
    const request =
        \\{"id":"test","command":"native-sdk.window.focus","payload":{}}
    ;
    try harness.runtime.dispatchPlatformEvent(app, .{ .bridge_message = .{ .bytes = request, .origin = "zero://app", .window_id = 1 } });
    try std.testing.expect(std.mem.indexOf(u8, harness.null_platform.lastBridgeResponse(), "permission_denied") == null);
    try harness.runtime.dispatchPlatformEvent(app, .{ .bridge_message = .{ .bytes = request, .origin = "https://ui.example.org", .window_id = 1 } });
    try std.testing.expect(std.mem.indexOf(u8, harness.null_platform.lastBridgeResponse(), "permission_denied") != null);
    try harness.runtime.openExternalUrl("https://example.org/docs/start");
    try std.testing.expectError(error.NavigationDenied, harness.runtime.openExternalUrl("https://example.org/private"));
    try std.testing.expectEqualStrings("https://example.org/docs/start", harness.null_platform.lastExternalUrl());
    harness.runtime.options.security.permissions = &.{};
    try harness.runtime.dispatchPlatformEvent(app, .{ .bridge_message = .{ .bytes = request, .origin = "zero://app", .window_id = 1 } });
    try std.testing.expect(std.mem.indexOf(u8, harness.null_platform.lastBridgeResponse(), "permission_denied") != null);
}

test "development uses the managed URL and explicit options remain authoritative" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const options = manifestDefaults();
    const dev_url = "http://127.0.0.1:7921/start?x=1";
    var dev = try withDevServer(options, arena.allocator(), dev_url);
    try std.testing.expectEqualStrings(dev_url, dev.frontendSource().bytes);
    try std.testing.expectEqualStrings("http://127.0.0.1:7921", dev.security.navigation.allowed_origins[2]);
    try std.testing.expectEqual(2, (try withDevServer(options, arena.allocator(), null)).security.navigation.allowed_origins.len);
    try std.testing.expectEqual(2, (try withDevServer(options, arena.allocator(), "https://ui.example.org/")).security.navigation.allowed_origins.len);
    var wildcard = options;
    wildcard.security.navigation.allowed_origins = &.{"*"};
    const dev_wildcard = try withDevServer(wildcard, arena.allocator(), dev_url);
    try std.testing.expectEqualStrings("http://127.0.0.1:7921", dev_wildcard.security.navigation.allowed_origins[1]);
    dev.security.navigation.allowed_origins = &.{};
    dev.icon_path = "override.ico";
    dev.credentials_enabled = false;
    var buffers: StateBuffers = .{};
    try std.testing.expectEqualStrings("override.ico", dev.appInfo(&buffers).icon_path);
    dev.icon_path = "";
    try std.testing.expectEqualStrings("", dev.appInfo(&buffers).icon_path);
    try std.testing.expect(!dev.credentials_enabled);
    try std.testing.expectEqual(0, dev.security.navigation.allowed_origins.len);
}

fn expectDevOrigin(url: []const u8, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const dev = try withDevServer(manifestDefaults(), arena.allocator(), url);
    try std.testing.expectEqualStrings(url, dev.frontendSource().bytes);
    const origins = dev.security.navigation.allowed_origins;
    try std.testing.expectEqualStrings(expected, origins[origins.len - 1]);
}

test "development origin omits the default HTTP port" {
    try expectDevOrigin("http://localhost:80/", "http://localhost");
}

test "development origin omits the default HTTPS port" {
    try expectDevOrigin("https://localhost:443/index.html", "https://localhost");
}

test "development origin lowercases scheme and host and keeps a custom port" {
    try expectDevOrigin("HTTP://LOCALHOST:5173/", "http://localhost:5173");
}
