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

pub const Policy = struct {
    permissions: []const []const u8 = &.{},
    navigation: NavigationPolicy = .{},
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
