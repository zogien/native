const std = @import("std");

pub const permission_updates = "updates";
pub const permission_window = "window";
pub const permission_command = "command";
pub const permission_view = "view";
pub const permission_dialog = "dialog";
pub const permission_filesystem = "filesystem";
pub const permission_clipboard = "clipboard";
pub const permission_network = "network";
pub const permission_notifications = "notifications";
pub const permission_credentials = "credentials";
pub const permission_keyboard_input = "keyboard_input";

pub const ExternalLinkAction = enum(c_int) {
    deny = 0,
    open_system_browser = 1,
};

pub const ExternalLinkPolicy = struct {
    action: ExternalLinkAction = .deny,
    allowed_urls: []const []const u8 = &.{},
};

pub const NavigationPolicy = struct {
    allowed_origins: []const []const u8 = &.{ "zero://app", "zero://inline" },
    external_links: ExternalLinkPolicy = .{},
};

/// How a page's request for one permission is answered (an entry of the
/// manifest's `webview.permissions`). Hosts take it by these values.
pub const WebViewPermissionPolicy = enum(u8) {
    /// The user is asked: in the engine's own prompt where it has one,
    /// otherwise in one the SDK shows.
    ask = 0,
    allow = 1,
    deny = 2,
};

/// The manifest's `webview.permissions`: one policy per permission a page
/// can request. Requests outside these kinds keep the engine's default.
pub const WebViewPermissions = struct {
    camera: WebViewPermissionPolicy = .ask,
    microphone: WebViewPermissionPolicy = .ask,
    geolocation: WebViewPermissionPolicy = .ask,
    notifications: WebViewPermissionPolicy = .ask,
    clipboard_read: WebViewPermissionPolicy = .ask,
};

pub const WebViewPermissionOverrides = struct {
    camera: ?WebViewPermissionPolicy = null,
    microphone: ?WebViewPermissionPolicy = null,
    geolocation: ?WebViewPermissionPolicy = null,
    notifications: ?WebViewPermissionPolicy = null,
    clipboard_read: ?WebViewPermissionPolicy = null,

    pub fn resolve(self: WebViewPermissionOverrides, app: WebViewPermissions) WebViewPermissions {
        var result: WebViewPermissions = .{};
        inline for (std.meta.fields(WebViewPermissions)) |field| {
            const inherited = @field(app, field.name);
            @field(result, field.name) = @field(self, field.name) orelse
                if (inherited == .allow) .ask else inherited;
        }
        return result;
    }
};

pub const WebViewPolicy = struct {
    label: []const u8,
    allowed_origins: []const []const u8,
    permissions: WebViewPermissionOverrides = .{},

    /// A child wildcard grants web navigation only. blob:, data: and
    /// about: URLs, which pages make themselves, pass with any list.
    /// Keep this in sync with platform/webview_policy.h.
    pub fn allowsUrl(self: WebViewPolicy, url: []const u8) bool {
        const scheme = urlScheme(url) orelse return false;
        if (std.mem.indexOfScalar(u8, url, 0) != null) return false;
        const web = isWebScheme(scheme);
        for ([_][]const u8{ "about", "data", "blob" }) |page| if (std.ascii.eqlIgnoreCase(scheme, page)) return true;
        const rest = url[scheme.len + 1 ..];
        if (!std.mem.startsWith(u8, rest, "//") or rest.len <= 2) return false;
        const origin = url[0 .. std.mem.indexOfAnyPos(u8, url, scheme.len + 3, "/?#") orelse url.len];
        for (self.allowed_origins) |entry| {
            if (std.mem.eql(u8, entry, "*")) {
                if (web) return true;
            } else if (std.mem.eql(u8, entry, origin) or std.mem.eql(u8, entry, url)) {
                return true;
            } else if (std.mem.endsWith(u8, entry, "*")) {
                const prefix = entry[0 .. entry.len - 1];
                if (externalWildcardPrefixValid(prefix) and std.mem.startsWith(u8, url, prefix)) return true;
            }
        }
        return false;
    }
};

pub const Policy = struct {
    permissions: []const []const u8 = &.{},
    navigation: NavigationPolicy = .{},
    webviews: []const WebViewPolicy = &.{},

    pub fn webView(self: Policy, label: []const u8) ?WebViewPolicy {
        if (std.mem.eql(u8, label, "main")) return null;
        for (self.webviews) |view| {
            if (std.mem.eql(u8, view.label, label)) return view;
        }
        return null;
    }

    /// The origin bridge policies judge a message by. Hosts report
    /// `zero://inline` for a document with no origin of its own, and an
    /// outside site can turn into one, such as a `blob:null` page. In a
    /// listed child that is the app's inline content only when the child's
    /// own list names it; otherwise it is "null", as the web writes it.
    pub fn bridgeOrigin(self: Policy, label: []const u8, origin: []const u8) []const u8 {
        const view = self.webView(label) orelse return origin;
        if (!std.mem.eql(u8, origin, "zero://inline")) return origin;
        for (view.allowed_origins) |entry| if (std.mem.eql(u8, entry, origin)) return origin;
        return "null";
    }
};

pub fn hasPermission(grants: []const []const u8, permission: []const u8) bool {
    for (grants) |grant| {
        if (std.mem.eql(u8, grant, permission)) return true;
    }
    return false;
}

pub fn hasPermissions(grants: []const []const u8, required: []const []const u8) bool {
    for (required) |permission| {
        if (!hasPermission(grants, permission)) return false;
    }
    return true;
}

pub fn allowsOrigin(allowed_origins: []const []const u8, origin: []const u8) bool {
    for (allowed_origins) |allowed| {
        if (std.mem.eql(u8, allowed, "*")) return true;
        if (std.mem.eql(u8, allowed, origin)) return true;
    }
    return false;
}

/// Whether `security.navigation.external_links` lets app code open `url`
/// with the system. The compiled authorization
/// (packages/core/src/authorization.ts) applies the same rules, and every
/// host matches page links by them too (src/platform/external_url_policy.h),
/// adding one of its own: an entry that is exactly an http(s) URL's origin
/// allows that URL.
///
/// - `*` allows every http: and https: URL, and nothing else;
/// - `scheme:*` allows every URL of that scheme, such as `mailto:*`;
/// - `http(s)://host/path*` allows the URLs that start with everything
///   before the `*`;
/// - any other entry allows exactly that URL.
///
/// `*` and `scheme:*` compare the URL's scheme without regard to ASCII
/// case; exact and prefix entries compare bytes. A URL whose scheme is
/// never an external link
/// (`neverExternalScheme`) matches no entry.
pub fn allowsExternalUrl(policy: ExternalLinkPolicy, url: []const u8) bool {
    if (policy.action != .open_system_browser) return false;
    for (policy.allowed_urls) |allowed| {
        if (externalUrlEntryMatches(allowed, url)) return true;
    }
    return false;
}

/// The schemes no `external_links` entry can allow: script, inline data,
/// local files, and the app's own pages are never handed to the system.
/// One-letter schemes are never external either: they are Windows drive
/// letters, which the shell opens as local paths.
pub const never_external_schemes = [_][]const u8{ "javascript", "data", "blob", "file", "about", "zero" };

/// The URL's scheme without its colon (a letter, then letters, digits,
/// `+`, `-` or `.`, then `:`), or null when it has none.
pub fn urlScheme(url: []const u8) ?[]const u8 {
    if (url.len == 0 or !std.ascii.isAlphabetic(url[0])) return null;
    for (url[1..], 1..) |ch, index| {
        if (ch == ':') return url[0..index];
        if (!std.ascii.isAlphanumeric(ch) and ch != '+' and ch != '-' and ch != '.') return null;
    }
    return null;
}

pub fn neverExternalScheme(scheme: []const u8) bool {
    if (scheme.len == 1) return true;
    for (never_external_schemes) |name| {
        if (std.ascii.eqlIgnoreCase(scheme, name)) return true;
    }
    return false;
}

fn isWebScheme(scheme: []const u8) bool {
    return std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "https");
}

fn externalUrlEntryMatches(entry: []const u8, url: []const u8) bool {
    const scheme = urlScheme(url);
    if (scheme) |name| {
        if (neverExternalScheme(name)) return false;
    }
    if (std.mem.eql(u8, entry, "*")) return if (scheme) |name| isWebScheme(name) else false;
    if (std.mem.eql(u8, entry, url)) return true;
    if (entry.len < 2 or entry[entry.len - 1] != '*') return false;
    if (entry[entry.len - 2] == ':') {
        if (urlScheme(entry)) |entry_scheme| {
            if (entry_scheme.len == entry.len - 2) {
                const name = scheme orelse return false;
                return std.ascii.eqlIgnoreCase(name, entry_scheme);
            }
        }
    }
    const prefix = entry[0 .. entry.len - 1];
    return externalWildcardPrefixValid(prefix) and std.mem.startsWith(u8, url, prefix);
}

fn externalWildcardPrefixValid(prefix: []const u8) bool {
    const scheme = if (std.mem.startsWith(u8, prefix, "https://"))
        "https://"
    else if (std.mem.startsWith(u8, prefix, "http://"))
        "http://"
    else
        return false;
    const rest = prefix[scheme.len..];
    const slash_index = std.mem.indexOfScalar(u8, rest, '/') orelse return false;
    return slash_index > 0;
}

test "permission checks require every requested grant" {
    try std.testing.expect(hasPermissions(&.{ permission_window, permission_filesystem }, &.{permission_window}));
    try std.testing.expect(!hasPermissions(&.{permission_window}, &.{ permission_window, permission_filesystem }));
}

test "origin checks support exact origins and wildcard" {
    try std.testing.expect(allowsOrigin(&.{ "zero://app", "zero://inline" }, "zero://inline"));
    try std.testing.expect(allowsOrigin(&.{"*"}, "https://example.invalid"));
    try std.testing.expect(!allowsOrigin(&.{"zero://app"}, "https://example.invalid"));
}

test "external URL checks require open-browser action and allowed URL pattern" {
    try std.testing.expect(!allowsExternalUrl(.{
        .action = .deny,
        .allowed_urls = &.{"https://example.com/*"},
    }, "https://example.com/docs"));
    try std.testing.expect(allowsExternalUrl(.{
        .action = .open_system_browser,
        .allowed_urls = &.{"https://example.com/*"},
    }, "https://example.com/docs"));
    try std.testing.expect(allowsExternalUrl(.{
        .action = .open_system_browser,
        .allowed_urls = &.{"https://example.com/docs"},
    }, "https://example.com/docs"));
    try std.testing.expect(!allowsExternalUrl(.{
        .action = .open_system_browser,
        .allowed_urls = &.{"https://example.com/*"},
    }, "https://other.example/docs"));
    try std.testing.expect(!allowsExternalUrl(.{
        .action = .open_system_browser,
        .allowed_urls = &.{"https://example.com/*"},
    }, "https://example.com.evil/docs"));
    try std.testing.expect(!allowsExternalUrl(.{
        .action = .open_system_browser,
        .allowed_urls = &.{"https://example.com*"},
    }, "https://example.com.evil/docs"));
}

test "external URL wildcard allows http and https only" {
    const star: ExternalLinkPolicy = .{ .action = .open_system_browser, .allowed_urls = &.{"*"} };
    for ([_][]const u8{ "http://example.com/", "https://example.com/docs?q=1", "HTTPS://EXAMPLE.COM/" }) |url| {
        try std.testing.expect(allowsExternalUrl(star, url));
    }
    for ([_][]const u8{
        "zoommtg://zoom.us/join?confno=1",      "smb://server/share",    "mailto:someone@example.com", "tel:+15550100",
        "file:///C:/Windows/System32/calc.exe", "javascript:alert(1)",   "data:text/html,<p>x</p>",    "blob:https://example.com/0b7c6e4e",
        "about:blank",                          "zero://app/index.html", "",                           "https",
        "://example.com",
    }) |url| {
        try std.testing.expect(!allowsExternalUrl(star, url));
    }
}

test "external URL entries name other schemes explicitly" {
    const policy: ExternalLinkPolicy = .{ .action = .open_system_browser, .allowed_urls = &.{ "*", "mailto:*", "zoommtg:*", "tel:+15550100" } };
    try std.testing.expect(allowsExternalUrl(policy, "mailto:someone@example.com"));
    try std.testing.expect(allowsExternalUrl(policy, "MAILTO:someone@example.com"));
    try std.testing.expect(allowsExternalUrl(policy, "zoommtg://zoom.us/join?confno=1"));
    try std.testing.expect(allowsExternalUrl(policy, "tel:+15550100"));
    try std.testing.expect(!allowsExternalUrl(policy, "tel:+15550101"));
    try std.testing.expect(!allowsExternalUrl(policy, "mailtox:someone@example.com"));
    try std.testing.expect(!allowsExternalUrl(policy, "smb://server/share"));
    try std.testing.expect(!allowsExternalUrl(.{ .action = .deny, .allowed_urls = &.{"mailto:*"} }, "mailto:someone@example.com"));
}

test "external URL entries never allow script, data, local or app URLs" {
    const policy: ExternalLinkPolicy = .{ .action = .open_system_browser, .allowed_urls = &.{
        "javascript:*",        "data:*",             "blob:*",                "file:*", "about:*", "zero:*",
        "javascript:alert(1)", "file:///etc/passwd", "zero://app/index.html",
    } };
    for ([_][]const u8{ "javascript:alert(1)", "JavaScript:alert(1)", "data:text/plain,x", "blob:https://example.com/0b7c6e4e", "file:///etc/passwd", "about:blank", "zero://app/index.html" }) |url| {
        try std.testing.expect(!allowsExternalUrl(policy, url));
    }
}

test "WebView permission overrides only inherit ask and deny" {
    inline for (std.meta.fields(WebViewPermissions)) |field| {
        for ([_]WebViewPermissionPolicy{ .ask, .deny, .allow }) |global| {
            var app: WebViewPermissions = .{};
            @field(app, field.name) = global;
            var overrides: WebViewPermissionOverrides = .{};
            try std.testing.expectEqual(if (global == .allow) WebViewPermissionPolicy.ask else global, @field(overrides.resolve(app), field.name));
            for ([_]WebViewPermissionPolicy{ .ask, .deny, .allow }) |answer| {
                @field(overrides, field.name) = answer;
                try std.testing.expectEqual(answer, @field(overrides.resolve(app), field.name));
            }
        }
    }
}

test "WebView wildcards are scoped to web and page-created schemes" {
    const view: WebViewPolicy = .{ .label = "browser", .allowed_origins = &.{"*"} };
    for ([_][]const u8{ "http://example.com", "HTTPS://example.org/path", "blob:null/abc", "data:text/plain,hi", "about:blank" }) |url|
        try std.testing.expect(view.allowsUrl(url));
    for ([_][]const u8{ "zero://app", "file:///", "mailto:user@example.com", "zoommtg://example.com", "javascript:void(0)" }) |url|
        try std.testing.expect(!view.allowsUrl(url));
    try std.testing.expect(allowsOrigin(&.{"*"}, "zero://app"));
}

test "WebView policies match origins and web path prefixes at boundaries" {
    const view: WebViewPolicy = .{ .label = "docs", .allowed_origins = &.{ "https://example.com", "https://docs.example.org/guide/*", "zero://app" } };
    try std.testing.expect(view.allowsUrl("https://example.com?tab=3"));
    try std.testing.expect(view.allowsUrl("https://docs.example.org/guide/start"));
    try std.testing.expect(view.allowsUrl("zero://app/index.html"));
    try std.testing.expect(!view.allowsUrl("https://example.com.other"));
    try std.testing.expect(!view.allowsUrl("https://docs.example.org/guides"));
    try std.testing.expect(!view.allowsUrl("zero://inline"));
    for ([_][]const u8{ "blob:https://example.com/id", "blob:null/id", "data:text/csv,a", "about:srcdoc" }) |url|
        try std.testing.expect(view.allowsUrl(url));
}

test "a listed child's opaque documents are not the app's inline content" {
    const policy: Policy = .{ .webviews = &.{
        .{ .label = "browser", .allowed_origins = &.{"*"} },
        .{ .label = "panel", .allowed_origins = &.{"zero://inline"} },
    } };
    try std.testing.expectEqualStrings("null", policy.bridgeOrigin("browser", "zero://inline"));
    try std.testing.expectEqualStrings("https://example.com", policy.bridgeOrigin("browser", "https://example.com"));
    for ([_][]const u8{ "panel", "main", "other" }) |label|
        try std.testing.expectEqualStrings("zero://inline", policy.bridgeOrigin(label, "zero://inline"));
}
