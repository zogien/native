//! Installations for all users (`native package --install-scope
//! machine`): how a root is recognized as one, and the names the updater
//! and the elevated launcher share when such an installation updates.
//!
//! An installation is for all users when the HKLM uninstall entry for its
//! bundle id records this root as its `InstallLocation`. Its root under
//! %ProgramFiles% is not writable by the user, so a release is staged per
//! user, and an elevated launcher installs it:
//!
//!   %LOCALAPPDATA%\native-sdk-updates\<bundle id>\
//!     release.zip            the downloaded archive, size and SHA-256 checked
//!     feed.json              the signed feed that named it, verbatim
//!     app.next\              the unpacked, checked release (stagedVersion)
//!     last-update-reported   the `.native-update-result` this user saw
//!
//!   <root>\.native-update-feed.json, <root>\.native-update.zip
//!                            the elevated launcher's own copies, the only
//!                            ones it reads after copying them

const std = @import("std");
const install_config = @import("config.zig");
const win = @import("win32.zig");

/// Under %LOCALAPPDATA%: the per-user staging directories, one per bundle id.
pub const staging_parent = "native-sdk-updates";
pub const staging_archive = "release.zip";
pub const staging_feed = "feed.json";
pub const staging_reported = "last-update-reported";
pub const root_feed_copy = ".native-update-feed.json";
pub const root_archive_copy = ".native-update.zip";

const path_units: usize = 2048;

/// Whether `root_path` is the installation for all users of `bundle_id`.
pub fn isMachineInstall(bundle_id: []const u8, root_path: []const u8) bool {
    var key_buffer: [512]u8 = undefined;
    const key = install_config.uninstallKey(&key_buffer, bundle_id) catch return false;
    var location_buffer: [path_units]u16 = undefined;
    const location = readString(win.HKEY_LOCAL_MACHINE, key, "InstallLocation", &location_buffer) orelse return false;
    if (root_path.len > path_units) return false;
    var root_buffer: [path_units]u16 = undefined;
    const root_len = std.unicode.wtf8ToWtf16Le(&root_buffer, root_path) catch return false;
    return samePath(location, root_buffer[0..root_len]);
}

/// Whether the current user has an installation of `bundle_id` of their own.
pub fn userInstallExists(bundle_id: []const u8) bool {
    var key_buffer: [512]u8 = undefined;
    const key = install_config.uninstallKey(&key_buffer, bundle_id) catch return false;
    var key_w: [600]u16 = undefined;
    const key_z = wideZ(&key_w, key) orelse return false;
    var handle: win.HKEY = undefined;
    if (win.RegOpenKeyExW(win.HKEY_CURRENT_USER, key_z, 0, win.KEY_READ, &handle) != win.ERROR_SUCCESS) return false;
    _ = win.RegCloseKey(handle);
    return true;
}

/// Reads a REG_SZ value into `output`; null when it is missing, of another
/// type, or longer than `output`.
fn readString(hive: win.HKEY, key_path: []const u8, name: []const u8, output: []u16) ?[]const u16 {
    var key_w: [600]u16 = undefined;
    const key_z = wideZ(&key_w, key_path) orelse return null;
    var name_w: [64]u16 = undefined;
    const name_z = wideZ(&name_w, name) orelse return null;
    var handle: win.HKEY = undefined;
    if (win.RegOpenKeyExW(hive, key_z, 0, win.KEY_READ, &handle) != win.ERROR_SUCCESS) return null;
    defer _ = win.RegCloseKey(handle);
    var kind: win.DWORD = 0;
    var size: win.DWORD = @intCast(output.len * 2);
    if (win.RegQueryValueExW(handle, name_z, null, &kind, std.mem.sliceAsBytes(output).ptr, &size) != win.ERROR_SUCCESS or kind != win.REG_SZ) return null;
    var length: usize = size / 2;
    while (length > 0 and output[length - 1] == 0) length -= 1;
    return output[0..length];
}

fn wideZ(buffer: []u16, value: []const u8) ?[*:0]const u16 {
    if (value.len + 1 > buffer.len) return null;
    const length = std.unicode.wtf8ToWtf16Le(buffer, value) catch return null;
    buffer[length] = 0;
    return @ptrCast(buffer.ptr);
}

/// Two Windows paths name the same folder: equal ignoring ASCII case,
/// separator style and trailing separators.
pub fn samePath(a: []const u16, b: []const u16) bool {
    const left = trimSeparators(a);
    const right = trimSeparators(b);
    if (left.len != right.len) return false;
    for (left, right) |x, y| {
        if (fold(x) != fold(y)) return false;
    }
    return true;
}

fn trimSeparators(value: []const u16) []const u16 {
    var length = value.len;
    while (length > 0 and (value[length - 1] == '\\' or value[length - 1] == '/')) length -= 1;
    return value[0..length];
}

fn fold(unit: u16) u16 {
    if (unit == '/') return '\\';
    return if (unit >= 'A' and unit <= 'Z') unit + 32 else unit;
}

test "install locations match the root whatever their case and trailing separator" {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    try std.testing.expect(samePath(L("C:\\Program Files\\Acme Notes"), L("c:\\program files\\ACME NOTES\\")));
    try std.testing.expect(samePath(L("C:/Program Files/Acme Notes"), L("C:\\Program Files\\Acme Notes")));
    try std.testing.expect(!samePath(L("C:\\Program Files\\Acme Notes"), L("C:\\Program Files\\Acme Notes 2")));
    try std.testing.expect(!samePath(L("C:\\Program Files\\Acme"), L("C:\\Users\\Me\\AppData\\Local\\Programs\\Acme")));
}
