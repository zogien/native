//! Host-linked tests. The desktop credential functions ignore the opaque
//! window host, so exercise the real services without starting a GUI.
const std = @import("std");
const sdk = @import("native_sdk");
const platform = sdk.platform;
const testing = std.testing;
const os = @import("builtin").os.tag;
const Desktop = switch (os) {
    .macos => platform.macos.MacPlatform,
    .linux => platform.linux.LinuxPlatform,
    .windows => platform.windows.WindowsPlatform,
    else => unreachable,
};

var host_token: u8 = 0;
var desktop: Desktop = .{
    .host = @ptrCast(&host_token),
    .web_engine = .system,
    .app_info = .{},
    .surface_value = .{},
};

const key: platform.CredentialKey = .{ .service = "dev.native-sdk.credential-test", .account = "test" };
const entry: platform.Credential = .{ .service = key.service, .account = key.account, .secret = "test" };

fn expectStatus(code: i64, domain: ?[]const u8) !void {
    const status = platform.lastCredentialStatus() orelse return error.MissingCredentialStatus;
    try testing.expectEqualStrings(@tagName(os), @tagName(status.platform));
    try testing.expectEqual(code, status.code);
    if (domain) |name| {
        try testing.expectEqualStrings(name, status.domain orelse return error.MissingDomain);
    } else try testing.expect(status.domain == null);
}

extern fn native_sdk_test_keychain_status(status: i32) void;
extern fn native_sdk_test_secret_api(available: c_int) void;

fn readOtherThread(result: *?platform.CredentialStatus) void {
    result.* = platform.lastCredentialStatus();
}

test "credential status preserves desktop failures and clears stale codes" {
    const services = desktop.platform().services;
    var buffer: [16]u8 = undefined;
    switch (os) {
        .macos => {
            defer native_sdk_test_keychain_status(0);
            for ([_]struct { code: i32, err: anyerror }{
                .{ .code = -25293, .err = error.AccessDenied }, // errSecAuthFailed
                .{ .code = -128, .err = error.AccessDenied }, // errSecUserCanceled
                .{ .code = -25308, .err = error.CredentialStoreLocked }, // errSecInteractionNotAllowed
                .{ .code = -2147416032, .err = error.CredentialStoreFailed }, // CSSMERR_CSP_OPERATION_AUTH_DENIED
            }) |case| {
                native_sdk_test_keychain_status(case.code);
                try testing.expectError(case.err, services.setCredential(entry));
                try expectStatus(case.code, null);
                try testing.expectError(case.err, services.getCredential(key, &buffer));
                try expectStatus(case.code, null);
                try testing.expectError(case.err, services.deleteCredential(key));
                try expectStatus(case.code, null);
            }

            try testing.expectError(error.CredentialStoreFailed, services.getCredential(.{ .service = "", .account = key.account }, &buffer));
            try testing.expect(platform.lastCredentialStatus() == null);
        },
        .linux => {
            native_sdk_test_secret_api(1);
            try testing.expectError(error.CredentialStoreLocked, services.getCredential(key, &buffer));
            try expectStatus(0, "test-locked");
            try testing.expectError(error.CredentialStoreFailed, services.setCredential(entry));
            try testing.expect(platform.lastCredentialStatus() == null);
            try testing.expectError(error.CredentialStoreFailed, services.deleteCredential(key));
            try expectStatus(-17, "test-store");
            native_sdk_test_secret_api(0);
            try testing.expectError(error.CredentialStoreLocked, services.setCredential(entry));
            try testing.expect(platform.lastCredentialStatus() == null);
        },
        .windows => {
            try testing.expectError(error.CredentialStoreFailed, services.setCredential(entry));
            try expectStatus(0x80000001, null);
            try testing.expectError(error.CredentialFieldTooLarge, services.setCredential(.{
                .service = key.service,
                .account = key.account,
                .secret = "x" ** 4096,
            }));
            try testing.expect(platform.lastCredentialStatus() == null);
        },
        else => unreachable,
    }
}

test "credential status follows the calling thread across runtime and platform calls" {
    if (os != .macos) return error.SkipZigTest;
    const harness = try sdk.TestHarness().create(testing.allocator, .{});
    defer harness.destroy(testing.allocator);
    const services = harness.runtime.options.platform.services;
    defer harness.runtime.options.platform.services = services;
    harness.runtime.options.platform.services = desktop.platform().services;
    native_sdk_test_keychain_status(-128);
    defer native_sdk_test_keychain_status(0);

    // Runtime translates AccessDenied to PermissionDenied. The native
    // diagnostic must still describe the underlying platform failure.
    try testing.expectError(error.PermissionDenied, harness.runtime.setCredential(entry));
    try expectStatus(-128, null);
    var other: ?platform.CredentialStatus = undefined;
    const worker = try std.Thread.spawn(.{}, readOtherThread, .{&other});
    worker.join();
    try testing.expect(other == null);
    try expectStatus(-128, null);

    try testing.expectError(error.InvalidCredentialOptions, harness.runtime.deleteCredential(.{ .service = "", .account = key.account }));
    try testing.expect(platform.lastCredentialStatus() == null);
    try testing.expectError(error.PermissionDenied, harness.runtime.setCredential(entry));
    try services.setCredential(entry); // Null platform.
    try testing.expect(platform.lastCredentialStatus() == null);
}

test "live Keychain round trip and miss clear the last native error" {
    if (os != .macos) return error.SkipZigTest;
    const services = desktop.platform().services;
    var nonce: [16]u8 = undefined;
    std.Io.random(testing.io, &nonce);
    const account = std.fmt.bytesToHex(nonce, .lower);
    const temporary: platform.CredentialKey = .{ .service = key.service, .account = &account };
    var buffer: [16]u8 = undefined;

    native_sdk_test_keychain_status(-128);
    defer native_sdk_test_keychain_status(0);
    try testing.expectError(error.AccessDenied, services.getCredential(temporary, &buffer));
    try expectStatus(-128, null);
    native_sdk_test_keychain_status(0);
    try services.setCredential(.{ .service = temporary.service, .account = temporary.account, .secret = entry.secret });
    errdefer services.deleteCredential(temporary) catch {};
    try testing.expect(platform.lastCredentialStatus() == null);
    try testing.expectEqualStrings(entry.secret, try services.getCredential(temporary, &buffer));
    try testing.expect(platform.lastCredentialStatus() == null);
    try services.deleteCredential(temporary);
    try testing.expect(platform.lastCredentialStatus() == null);

    native_sdk_test_keychain_status(-25308);
    try testing.expectError(error.CredentialStoreLocked, services.getCredential(temporary, &buffer));
    try expectStatus(-25308, null);
    native_sdk_test_keychain_status(0);
    try testing.expectError(error.CredentialNotFound, services.getCredential(temporary, &buffer));
    try testing.expect(platform.lastCredentialStatus() == null);
}

test "credential status clears when WebView set, get or delete omits account" {
    if (os != .macos) return error.SkipZigTest;
    const harness = try sdk.TestHarness().createWithCredentials(testing.allocator, .{});
    defer harness.destroy(testing.allocator);
    const origins = [_][]const u8{"zero://inline"};
    const grants = [_][]const u8{sdk.security.permission_credentials};
    const commands = [_]sdk.bridge.CommandPolicy{
        .{ .name = "native-sdk.platform.supports", .origins = &origins },
        .{ .name = "native-sdk.credentials.set", .permissions = &grants, .origins = &origins },
        .{ .name = "native-sdk.credentials.get", .permissions = &grants, .origins = &origins },
        .{ .name = "native-sdk.credentials.delete", .permissions = &grants, .origins = &origins },
    };
    harness.runtime.options.builtin_bridge = .{ .enabled = true, .commands = &commands };
    var state: u8 = 0;
    const app: sdk.App = .{ .context = &state, .name = "credential-bridge-probe", .source = platform.WebViewSource.html("<p>Credentials</p>") };
    const services = desktop.platform().services;
    native_sdk_test_keychain_status(-128);
    defer native_sdk_test_keychain_status(0);

    // A validation error in another bridge command must leave the diagnostic intact.
    try testing.expectError(error.AccessDenied, services.setCredential(entry));
    try harness.runtime.dispatchPlatformEvent(app, .{ .bridge_message = .{
        .bytes = "{\"id\":\"other\",\"command\":\"native-sdk.platform.supports\",\"payload\":{}}",
        .origin = "zero://inline",
    } });
    try testing.expect(std.mem.indexOf(u8, harness.null_platform.lastBridgeResponse(), "\"code\":\"invalid_request\"") != null);
    try expectStatus(-128, null);

    inline for (.{ "set", "get", "delete" }) |verb| {
        try testing.expectError(error.AccessDenied, services.setCredential(entry));
        try expectStatus(-128, null);
        try harness.runtime.dispatchPlatformEvent(app, .{ .bridge_message = .{
            .bytes = "{\"id\":\"" ++ verb ++ "\",\"command\":\"native-sdk.credentials." ++ verb ++ "\",\"payload\":{\"service\":\"dev.native-sdk.credential-test\",\"secret\":\"test\"}}",
            .origin = "zero://inline",
        } });
        var expected: [256]u8 = undefined;
        try testing.expectEqualStrings(
            sdk.bridge.writeErrorResponse(&expected, verb, .invalid_request, "Credential options are invalid"),
            harness.null_platform.lastBridgeResponse(),
        );
        try testing.expect(platform.lastCredentialStatus() == null);
    }
}
