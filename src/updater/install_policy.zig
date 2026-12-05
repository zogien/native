//! Version gate used by Cocoa staging and by the independently linked
//! privileged helper. Only the installed app supplies the trusted keys.
const std = @import("std");
const feed = @import("feed.zig");

pub export fn native_sdk_install_release_applies(
    installed: [*:0]const u8,
    candidate: [*:0]const u8,
    bundle_id: [*:0]const u8,
    keys: [*:0]const u8,
    envelope: ?[*]const u8,
    envelope_len: usize,
    archive_bytes: u64,
    digest: ?[*]const u8,
) callconv(.c) c_int {
    const current = std.mem.span(installed);
    const version = std.mem.span(candidate);
    // Legacy stages have just a version. They can only move forwards.
    if (envelope_len == 0) return @intFromBool(feed.versionApplies(current, version, false) catch false);
    const bytes = envelope orelse return 0;
    var verified = feed.verifyEnvelopeWithPolicy(std.heap.page_allocator, bytes[0..envelope_len], std.mem.span(keys), .{ .allow_loopback_http = true }) catch return 0;
    defer verified.deinit(std.heap.page_allocator);
    const release = verified.release;
    if (!std.mem.eql(u8, version, release.version)) return 0;
    // A privileged install binds the archive it copies to the signed
    // release. A user-writable stage has already verified and unpacked it.
    if (digest) |hash| {
        if (release.archive_bytes != archive_bytes or !std.mem.eql(u8, release.sha256, hash[0..64])) return 0;
    }
    return @intFromBool(feed.releaseApplies(release, std.mem.span(bundle_id), current, feed.currentTarget() orelse return 0) catch false);
}

test "a helper downgrade needs the installed key's signature for this archive and version" {
    const target = feed.currentTarget() orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const pair = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic([_]u8{3} ** 32);
    var key_buf: [45]u8 = @splat(0);
    _ = feed.testPublicKey(pair, key_buf[0..44]);
    const keys = key_buf[0..44 :0];
    const digest = "a" ** 64;
    for ([_]bool{ false, true }) |allow| {
        const json = try std.fmt.allocPrint(allocator, "{{\"bundle_id\":\"dev.test\",\"version\":\"1.0.1\",\"target\":\"{s}\",\"archive_url\":\"https://example.com/app.zip\",\"archive_bytes\":42,\"sha256\":\"{s}\",\"allow_downgrade\":{}}}", .{ target, digest, allow });
        defer allocator.free(json);
        const proof = try feed.testEnvelopeAlloc(allocator, pair, json);
        defer allocator.free(proof);
        try std.testing.expectEqual(@as(c_int, @intFromBool(allow)), native_sdk_install_release_applies("1.1.0", "1.0.1", "dev.test", keys, proof.ptr, proof.len, 42, digest));
        try std.testing.expectEqual(0, native_sdk_install_release_applies("1.1.0", "1.0.1", "dev.test", keys, proof.ptr, proof.len, 43, digest));
        try std.testing.expectEqual(0, native_sdk_install_release_applies("1.1.0", "1.0.1", "dev.test", keys, proof.ptr, proof.len, 42, "b" ** 64));
        try std.testing.expectEqual(0, native_sdk_install_release_applies("1.1.0", "1.0.1", "dev.other", keys, proof.ptr, proof.len, 42, digest));
        try std.testing.expectEqual(0, native_sdk_install_release_applies("1.1.0", "1.0.0", "dev.test", keys, proof.ptr, proof.len, 42, digest));
    }
    try std.testing.expectEqual(0, native_sdk_install_release_applies("1.1.0", "1.0.1", "dev.test", keys, null, 0, 42, digest));
}
