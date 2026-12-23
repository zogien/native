const std = @import("std");
const security = @import("../security/root.zig");

/// Mirrors native_sdk_webview_policy_t. Keep each origin separate so no
/// delimiter or fixed-size host buffer can change what a policy grants.
pub const WebViewPolicy = extern struct {
    label: [*:0]const u8,
    origins: [*]const [*:0]const u8,
    count: usize,
    permissions: [5]c_int,
};

/// Hosts borrow this table from configuration until replacement or teardown.
pub const WebViewPolicies = struct {
    storage: std.heap.ArenaAllocator = .init(std.heap.page_allocator),

    pub fn deinit(self: *WebViewPolicies) void {
        self.storage.deinit();
    }

    pub fn replace(self: *WebViewPolicies, policies: []const security.WebViewPolicy, app: security.WebViewPermissions) ![]const WebViewPolicy {
        var next: WebViewPolicies = .{};
        errdefer next.deinit();
        const allocator = next.storage.allocator();
        const table = try allocator.alloc(WebViewPolicy, policies.len);
        for (table, policies) |*item, view| {
            if (std.mem.indexOfScalar(u8, view.label, 0) != null) return error.InvalidWebViewLabel;
            const origins = try allocator.alloc([*:0]const u8, view.allowed_origins.len);
            for (origins, view.allowed_origins) |*target, origin| {
                if (std.mem.indexOfScalar(u8, origin, 0) != null) return error.InvalidOrigin;
                target.* = try allocator.dupeZ(u8, origin);
            }
            const permissions = view.permissions.resolve(app);
            item.* = .{
                .label = try allocator.dupeZ(u8, view.label),
                .origins = origins.ptr,
                .count = origins.len,
                .permissions = .{
                    @intFromEnum(permissions.camera),         @intFromEnum(permissions.microphone),
                    @intFromEnum(permissions.geolocation),    @intFromEnum(permissions.notifications),
                    @intFromEnum(permissions.clipboard_read),
                },
            };
        }
        self.deinit();
        self.* = next;
        return table;
    }
};

pub fn join(values: []const []const u8, buffer: []u8) ![]const u8 {
    var offset: usize = 0;
    for (values, 0..) |value, index| {
        if (index > 0) {
            if (offset >= buffer.len) return error.NoSpaceLeft;
            buffer[offset] = '\n';
            offset += 1;
        }
        if (offset + value.len > buffer.len) return error.NoSpaceLeft;
        @memcpy(buffer[offset .. offset + value.len], value);
        offset += value.len;
    }
    return buffer[0..offset];
}

test "host WebView policy storage preserves long lists and resolves all permissions" {
    var storage: WebViewPolicies = .{};
    defer storage.deinit();
    const long = "https://example.com/" ++ "x" ** 4096;
    const table = try storage.replace(&.{.{
        .label = "browser",
        .allowed_origins = &.{ long, "zero://app" },
        .permissions = .{ .geolocation = .allow, .notifications = .deny, .clipboard_read = .ask },
    }}, .{ .camera = .allow, .microphone = .deny, .clipboard_read = .deny });
    try std.testing.expectEqualSlices(c_int, &.{ 0, 2, 1, 2, 0 }, &table[0].permissions);
    try std.testing.expectEqualStrings(long, std.mem.span(table[0].origins[0]));
    try std.testing.expectEqualStrings("zero://app", std.mem.span(table[0].origins[1]));
    try std.testing.expectError(error.InvalidOrigin, storage.replace(&.{.{ .label = "bad", .allowed_origins = &.{"*\x00bad"} }}, .{}));
    try std.testing.expectEqualStrings("browser", std.mem.span(table[0].label));
    var buffer: [4096]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, join(&.{long}, &buffer));
}
