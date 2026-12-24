const std = @import("std");
const geometry = @import("geometry");
const platform = @import("../platform/root.zig");

pub const RuntimeSourceStorage = struct {
    bytes: [platform.max_window_source_bytes]u8 = undefined,
    asset_root_path: [platform.max_window_source_path_bytes]u8 = undefined,
    asset_entry: [platform.max_window_source_path_bytes]u8 = undefined,
    asset_origin: [platform.max_window_source_path_bytes]u8 = undefined,
    /// A window's `RuntimeWindow.app_page`; unused in the runtime's copy
    /// of the app source.
    app_page: [platform.max_window_source_path_bytes]u8 = undefined,
};

pub fn copySourceInto(storage: *RuntimeSourceStorage, source: platform.WebViewSource) !platform.WebViewSource {
    var copied = source;
    copied.bytes = try copyWindowSourceField(&storage.bytes, source.bytes);
    if (source.asset_options) |assets| {
        copied.asset_options = .{
            .root_path = try copyWindowSourceField(&storage.asset_root_path, assets.root_path),
            .entry = try copyWindowSourceField(&storage.asset_entry, assets.entry),
            .origin = try copyWindowSourceField(&storage.asset_origin, assets.origin),
            .spa_fallback = assets.spa_fallback,
        };
    }
    return copied;
}

pub const RuntimeWindow = struct {
    webview_reload_token: ?u64 = null,
    last_webview_recovery_ns: ?u64 = null,
    info: platform.WindowInfo = .{},
    main_view_id: platform.ViewId = 0,
    source: ?platform.WebViewSource = null,
    source_reloads_from_app: bool = false,
    /// The page of the app's frontend that the window's `main` WebView
    /// shows instead of the app's entry (`zero://app/<page>` on a shell
    /// window's `main` view), or null. Hot reload resolves it again
    /// against the reloaded app source. Slices into `source_storage`.
    app_page: ?[]const u8 = null,
    /// Retained so hot reload never materializes an app WebView in a
    /// deliberately sourceless canvas window.
    source_policy: WindowSourcePolicy = .allow_source_less,
    /// Creation-time show policy retained so Runtime.showWindow mirrors
    /// whether the native host passively orders front or activates.
    activate_on_show: bool = true,
    /// Creation-time persistence policy (`WindowOptions.restore_state`):
    /// false keeps the window out of the window-state store entirely,
    /// so a window that never restores never writes a record either.
    restore_state: bool = true,
    /// The placement last seen for this window while it was open — the
    /// host's placement query answer, else the frame event's own values.
    /// A close event persists this instead of its own geometry when the
    /// host cannot answer for the closed window.
    last_placement: ?platform.WindowPlacement = null,
    /// Digest of the record this window last wrote to the window-state
    /// store; an event whose record digests the same skips the write.
    persisted_digest: ?u64 = null,
    main_frame: geometry.RectF = geometry.RectF.init(0, 0, 0, 0),
    main_frame_set: bool = false,
    main_layer: i32 = 0,
    main_parent: ?[]const u8 = null,
    main_zoom: f64 = 1.0,
    main_focused: bool = false,
    label_storage: [platform.max_window_label_bytes]u8 = undefined,
    title_storage: [platform.max_window_title_bytes]u8 = undefined,
    main_parent_storage: [platform.max_view_label_bytes]u8 = undefined,
    /// The window's copy of its WebView source, allocated from the
    /// runtime's `owned_allocator` the first time the window takes a
    /// source and freed when the window is removed; null before. `source`
    /// slices into it.
    source_storage: ?*RuntimeSourceStorage = null,

    /// A table move copies inline storage but its slices still address the
    /// old slot. Rebind every inline-owned field before that slot can be
    /// reused. The source storage is heap-owned, so `source` moves with
    /// its pointer and needs no rebinding.
    pub fn rebindStorage(self: *RuntimeWindow) void {
        self.info.label = self.label_storage[0..self.info.label.len];
        self.info.title = self.title_storage[0..self.info.title.len];
        if (self.main_parent) |parent| self.main_parent = self.main_parent_storage[0..parent.len];
    }
};

pub const RuntimeMainWebViewState = struct {
    frame: geometry.RectF = geometry.RectF.init(0, 0, 0, 0),
    frame_set: bool = false,
    layer: i32 = 0,
    parent: ?[]const u8 = null,
    parent_storage: [platform.max_view_label_bytes]u8 = undefined,
};

pub const RuntimeWebView = struct {
    visible: bool = true,
    current_url: []const u8 = "",
    // Both URLs and the title fit together once the event has been serialized.
    navigation_storage: [platform.max_window_event_detail_bytes]u8 = undefined,
    loading: bool = false,
    title: []const u8 = "",
    @"error": ?platform.WebViewLoadError = null,
    omitted_error_url_hash: ?u64 = null,
    can_go_back: bool = false,
    can_go_forward: bool = false,
    has_navigation: bool = false,
    omitted_url_hash: ?u64 = null,
    webview_reload_token: ?u64 = null,
    last_webview_recovery_ns: ?u64 = null,
    window_drag_regions: bool = false,
    id: platform.ViewId = 0,
    window_id: platform.WindowId = 1,
    label: []const u8 = "",
    parent: ?[]const u8 = null,
    url: []const u8 = "",
    frame: geometry.RectF = geometry.RectF.init(0, 0, 0, 0),
    local_frame: geometry.RectF = geometry.RectF.init(0, 0, 0, 0),
    layer: i32 = 0,
    zoom: f64 = 1.0,
    transparent: bool = false,
    bridge_enabled: bool = false,
    focused: bool = false,
    open: bool = false,
    label_storage: [platform.max_webview_label_bytes]u8 = undefined,
    parent_storage: [platform.max_view_label_bytes]u8 = undefined,
    url_storage: [platform.max_webview_url_bytes]u8 = undefined,

    pub fn bindNavigation(self: *RuntimeWebView) void {
        const title_end = self.current_url.len + self.title.len;
        self.current_url = self.navigation_storage[0..self.current_url.len];
        self.title = self.navigation_storage[self.current_url.len..title_end];
        if (self.@"error") |*failure| failure.url = self.navigation_storage[title_end..][0..failure.url.len];
    }

    fn sameLoadError(self: *const RuntimeWebView, failure: ?platform.WebViewLoadError) bool {
        const previous = self.@"error" orelse return failure == null;
        const next = failure orelse return false;
        return previous.reason == next.reason and std.mem.eql(u8, previous.url, next.url);
    }

    pub fn updateNavigation(self: *RuntimeWebView, nav: platform.WebViewNavigationEvent, url_hash: ?u64, error_hash: ?u64) bool {
        if (self.has_navigation and self.omitted_url_hash == url_hash and self.omitted_error_url_hash == error_hash and
            self.can_go_back == nav.can_go_back and self.can_go_forward == nav.can_go_forward and self.loading == nav.loading and
            std.mem.eql(u8, self.current_url, nav.url) and std.mem.eql(u8, self.title, nav.title) and
            self.sameLoadError(nav.@"error")) return false;

        self.has_navigation = true;
        self.omitted_url_hash = url_hash;
        self.omitted_error_url_hash = error_hash;
        self.can_go_back = nav.can_go_back;
        self.can_go_forward = nav.can_go_forward;
        self.loading = nav.loading;
        self.current_url = nav.url;
        self.title = nav.title;
        self.@"error" = nav.@"error";
        var stream = std.Io.Writer.fixed(&self.navigation_storage);
        stream.writeAll(nav.url) catch unreachable;
        stream.writeAll(nav.title) catch unreachable;
        if (nav.@"error") |failure| stream.writeAll(failure.url) catch unreachable;
        self.bindNavigation();
        return true;
    }
};

pub const RuntimeTrayItem = struct {
    id: platform.TrayItemId = 0,
    command: []const u8 = "",
    label: []const u8 = "",
    separator: bool = false,
    enabled: bool = true,
    detail: []const u8 = "",
    role: platform.TrayItemRole = .command,
    key: []const u8 = "",
    modifiers: platform.ShortcutModifiers = .{},
    command_storage: [platform.max_tray_item_command_bytes]u8 = undefined,
    label_storage: [platform.max_tray_item_label_bytes]u8 = undefined,
    detail_storage: [platform.max_tray_item_detail_bytes]u8 = undefined,
    key_storage: [platform.max_menu_key_bytes]u8 = undefined,
    segment_options: [platform.max_tray_segment_options]platform.TraySegmentOption = undefined,
    segment_option_label_storage: [platform.max_tray_segment_options][platform.max_tray_segment_label_bytes]u8 = undefined,
    segment_option_command_storage: [platform.max_tray_segment_options][platform.max_tray_item_command_bytes]u8 = undefined,
    segment_option_count: usize = 0,
    segmented: ?platform.TraySegmentedRow = null,
    metric_primary_storage: [platform.max_tray_item_label_bytes]u8 = undefined,
    metric_secondary_storage: [platform.max_tray_item_detail_bytes]u8 = undefined,
    metric_accessibility_storage: [platform.max_tray_chart_text_bytes]u8 = undefined,
    metric: ?platform.TrayMetricRow = null,
    chart_values: [platform.max_tray_chart_values]f32 = undefined,
    chart_leading_caption_storage: [platform.max_tray_chart_text_bytes]u8 = undefined,
    chart_trailing_summary_storage: [platform.max_tray_chart_text_bytes]u8 = undefined,
    chart_accessibility_label_storage: [platform.max_tray_chart_text_bytes]u8 = undefined,
    chart: ?platform.TrayChartRow = null,
};

/// One status item's menu rows, sized by `platform.max_tray_items`. A
/// status item allocates its block when it is created and frees it when
/// it is removed, so unused status item slots hold no menu storage.
pub const RuntimeTrayItems = [platform.max_tray_items]RuntimeTrayItem;

pub const RuntimeStatusItem = struct {
    id: platform.StatusItemId = 0,
    active: bool = false,
    visible: bool = true,
    title: []const u8 = "",
    title_storage: [platform.max_tray_title_bytes]u8 = undefined,
    /// The menu rows (see `RuntimeTrayItems`); null while the slot is
    /// unused. The first `item_count` rows are live.
    items: ?*RuntimeTrayItems = null,
    item_count: usize = 0,

    /// The live menu rows: empty for a slot without menu storage.
    pub fn trayItems(self: *const RuntimeStatusItem) []const RuntimeTrayItem {
        const items = self.items orelse return &.{};
        return items[0..self.item_count];
    }
};

pub const ShellApplyMode = enum {
    create,
    update,
};

pub const WindowSourcePolicy = enum {
    require_source,
    allow_source_less,
    /// Never host the app webview source, even when one is loaded: the
    /// shape for model-driven canvas windows whose whole content is
    /// their gpu_surface view.
    never_source,
};

pub const FocusTraversalDirection = enum {
    next,
    previous,
};

pub fn sourceWebViewUrl(source: ?platform.WebViewSource) []const u8 {
    const value = source orelse return "";
    return switch (value.kind) {
        .html => "zero://inline",
        .url, .assets => value.bytes,
    };
}

/// What a shell window's `main` WebView view shows, read from its `url`.
pub const MainViewPage = union(enum) {
    /// The app's own WebView source: `zero://inline`, or the app origin
    /// alone.
    app_source,
    /// A page of the app's frontend, as a path below its root.
    app_page: []const u8,
    /// A page outside the app's frontend, loaded as declared.
    url: []const u8,
};

/// Classify a `main` view `url`. The app's pages live under `zero://app`
/// whatever origin the app serves its assets from, so one url names the
/// same page with packaged assets and with a dev server, the way Tauri
/// resolves a window's app path against either. `zero://inline` names
/// the app's inline source, so it only stands alone.
pub fn mainViewPage(url: []const u8) error{InvalidWebViewUrl}!MainViewPage {
    if (originPath(url, "zero://inline")) |path| {
        if (path.len > 0) return error.InvalidWebViewUrl;
        return .app_source;
    }
    const path = originPath(url, "zero://app") orelse return .{ .url = url };
    if (path.len == 0) return .app_source;
    try validateAppPage(path);
    return .{ .app_page = path };
}

/// The source that shows `page` of the app's frontend: the app's asset
/// tree with `page` as its entry, or `page` resolved against the app's
/// dev server URL (written into `url_buffer`). The page the app source
/// already opens keeps that source. An inline or missing app source has
/// no pages to resolve against.
pub fn appPageSource(app_source: ?platform.WebViewSource, page: []const u8, url_buffer: []u8) !platform.WebViewSource {
    const source = app_source orelse return error.MissingAppPages;
    if (isAppEntry(page, source)) return source;
    switch (source.kind) {
        .html => return error.MissingAppPages,
        .assets => {
            var resolved = source;
            resolved.asset_options.?.entry = page;
            return resolved;
        },
        .url => return platform.WebViewSource.url(try joinUrl(source.bytes, page, url_buffer)),
    }
}

/// The path after `origin` in `url` without its leading slashes, or null
/// when `url` is not under `origin`. A query or fragment right after the
/// origin stays in the path so the caller can refuse it.
fn originPath(url: []const u8, origin: []const u8) ?[]const u8 {
    if (origin.len == 0 or !std.mem.startsWith(u8, url, origin)) return null;
    const rest = url[origin.len..];
    if (rest.len > 0 and rest[0] != '/' and rest[0] != '?' and rest[0] != '#') return null;
    return std.mem.trimStart(u8, rest, "/");
}

/// A page path every host serves from the asset tree as written: named
/// segments without `.`/`..`, no query or fragment (the hosts load an
/// asset entry as a path), and none of the bytes a host refuses.
fn validateAppPage(path: []const u8) error{InvalidWebViewUrl}!void {
    var segments = std.mem.splitScalar(u8, path, '/');
    while (segments.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return error.InvalidWebViewUrl;
        for (segment) |ch| {
            if (ch < 0x20 or ch == 0x7f or ch == '\\' or ch == ':' or ch == '?' or ch == '#') return error.InvalidWebViewUrl;
        }
    }
}

/// Whether `page` names the page the app source already opens: its asset
/// entry, or `index.html`, which names the entry under every source, the
/// way Tauri's default window url `index.html` is the app's own URL. A
/// `main` view could only ever load the app source before its `url` was
/// honored, so `zero://app/index.html` placeholders keep doing that.
fn isAppEntry(page: []const u8, source: platform.WebViewSource) bool {
    if (std.mem.eql(u8, page, "index.html")) return true;
    return source.kind == .assets and std.mem.eql(u8, page, std.mem.trimStart(u8, source.asset_options.?.entry, "/"));
}

/// `page` resolved against the directory of `base`, as a browser
/// resolves a relative path: the query and fragment of `base` drop, and
/// its last path segment is replaced.
fn joinUrl(base: []const u8, page: []const u8, buffer: []u8) ![]const u8 {
    const authority = (std.mem.indexOf(u8, base, "://") orelse return error.InvalidWebViewUrl) + 3;
    const end = std.mem.indexOfAnyPos(u8, base, authority, "?#") orelse base.len;
    const directory = if (std.mem.indexOfScalarPos(u8, base[0..end], authority, '/')) |path_start|
        base[0 .. path_start + std.mem.lastIndexOfScalar(u8, base[path_start..end], '/').? + 1]
    else
        base[0..end];
    const separator: []const u8 = if (directory[directory.len - 1] == '/') "" else "/";
    const joined = std.fmt.bufPrint(buffer, "{s}{s}{s}", .{ directory, separator, page }) catch return error.WebViewUrlTooLarge;
    if (joined.len > platform.max_webview_url_bytes) return error.WebViewUrlTooLarge;
    return joined;
}

test "main view urls name the app source, an app page, or an outside page" {
    // The inline placeholder and the bare app origin name the app source.
    for ([_][]const u8{ "zero://inline", "zero://inline/", "zero://app", "zero://app/" }) |url| {
        try std.testing.expectEqual(MainViewPage.app_source, try mainViewPage(url));
    }

    try std.testing.expectEqualStrings("main.html", (try mainViewPage("zero://app//main.html")).app_page);
    try std.testing.expectEqualStrings("palette.html", (try mainViewPage("zero://app/palette.html")).app_page);
    try std.testing.expectEqualStrings("tools/palette.html", (try mainViewPage("zero://app/tools/palette.html")).app_page);
    // Only `zero://app` names the app's pages: a longer host, or a custom
    // asset origin, is another site.
    try std.testing.expectEqualStrings("zero://application/x.html", (try mainViewPage("zero://application/x.html")).url);
    try std.testing.expectEqualStrings("https://example.com/docs", (try mainViewPage("https://example.com/docs")).url);
    try std.testing.expectEqualStrings("https://app.example/x.html", (try mainViewPage("https://app.example/x.html")).url);

    for ([_][]const u8{
        "zero://inline/child",   "zero://inline?x",           "zero://app?mode=compact",
        "zero://app/p.html?x=1", "zero://app/p.html#section", "zero://app/../secret.html",
        "zero://app/a/./b.html", "zero://app/tools/",         "zero://app/a//b.html",
        "zero://app/C:/x.html",  "zero://app/a\\b.html",      "zero://app/a\x00.html",
    }) |url| {
        try std.testing.expectError(error.InvalidWebViewUrl, mainViewPage(url));
    }
}

test "app pages resolve against the asset tree or the dev server" {
    var buffer: [platform.max_webview_url_bytes]u8 = undefined;
    const assets = platform.WebViewSource.assets(.{ .root_path = "assets", .entry = "main.html", .origin = "zero://app", .spa_fallback = false });
    const page = try appPageSource(assets, "palette.html", &buffer);
    try std.testing.expectEqual(platform.WebViewSourceKind.assets, page.kind);
    try std.testing.expectEqualStrings("assets", page.asset_options.?.root_path);
    try std.testing.expectEqualStrings("palette.html", page.asset_options.?.entry);
    try std.testing.expectEqualStrings("zero://app", page.asset_options.?.origin);
    try std.testing.expect(!page.asset_options.?.spa_fallback);

    // The page the app source opens keeps it: the asset entry, and
    // `index.html` under every source, like Tauri's bare app URL.
    try std.testing.expectEqualDeep(assets, try appPageSource(assets, "main.html", &buffer));
    try std.testing.expectEqualDeep(assets, try appPageSource(assets, "index.html", &buffer));
    const dev = platform.WebViewSource.url("http://127.0.0.1:5173/?debug=1");
    try std.testing.expectEqualDeep(dev, try appPageSource(dev, "index.html", &buffer));
    const inline_source = platform.WebViewSource.html("<p>app</p>");
    try std.testing.expectEqualDeep(inline_source, try appPageSource(inline_source, "index.html", &buffer));

    const cases = [_]struct { base: []const u8, expected: []const u8 }{
        .{ .base = "http://127.0.0.1:5173/", .expected = "http://127.0.0.1:5173/tools/palette.html" },
        .{ .base = "http://127.0.0.1:5173", .expected = "http://127.0.0.1:5173/tools/palette.html" },
        .{ .base = "http://127.0.0.1:5173/app/index.html?debug=1#top", .expected = "http://127.0.0.1:5173/app/tools/palette.html" },
        .{ .base = "http://127.0.0.1:5173?debug=1", .expected = "http://127.0.0.1:5173/tools/palette.html" },
    };
    for (cases) |case| {
        const resolved = try appPageSource(platform.WebViewSource.url(case.base), "tools/palette.html", &buffer);
        try std.testing.expectEqual(platform.WebViewSourceKind.url, resolved.kind);
        try std.testing.expectEqualStrings(case.expected, resolved.bytes);
    }

    try std.testing.expectError(error.MissingAppPages, appPageSource(platform.WebViewSource.html("<p>app</p>"), "palette.html", &buffer));
    try std.testing.expectError(error.MissingAppPages, appPageSource(null, "palette.html", &buffer));
    var small: [24]u8 = undefined;
    try std.testing.expectError(error.WebViewUrlTooLarge, appPageSource(platform.WebViewSource.url("http://127.0.0.1:5173/"), "palette.html", &small));
}

fn copyWindowSourceField(buffer: []u8, value: []const u8) ![]const u8 {
    if (value.len > buffer.len) return error.WindowSourceTooLarge;
    @memcpy(buffer[0..value.len], value);
    return buffer[0..value.len];
}
