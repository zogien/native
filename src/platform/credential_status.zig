const std = @import("std");

const Platform = enum { macos, windows, linux };

/// Native error behind a failed desktop credential operation.
pub const CredentialStatus = struct {
    platform: Platform,
    code: i64,
    /// The interned GError domain on Linux, null elsewhere.
    domain: ?[]const u8 = null,
};

pub threadlocal var last: ?CredentialStatus = null;

/// Matches native_sdk_credential_status_t in credential_status.h.
pub const NativeStatus = extern struct {
    code: i64 = 0,
    domain: ?[*:0]const u8 = null,

    /// Keep the platform's existing result mapping authoritative. In particular,
    /// a native "not found" code on a read or delete is not a diagnostic.
    pub fn record(self: NativeStatus, platform: Platform, err: anyerror) void {
        switch (err) {
            error.CredentialStoreLocked, error.AccessDenied, error.CredentialStoreFailed => {},
            else => return,
        }
        if (platform == .linux) {
            if (self.domain == null) return;
        } else if (self.code == 0) return;
        last = .{
            .platform = platform,
            .code = self.code,
            .domain = if (self.domain) |domain| std.mem.span(domain) else null,
        };
    }
};
