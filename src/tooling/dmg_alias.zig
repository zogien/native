//! Version 2 Alias Manager record for the mounted HFS+ image's background.
//! Finder can resolve it after the image moves by volume identity, catalog
//! node IDs and volume-relative path. Never store the build host's mount path.
const std = @import("std");

fn tag(w: *std.Io.Writer, id: i16, bytes: []const u8) !void {
    try w.writeInt(i16, id, .big);
    try w.writeInt(u16, @intCast(bytes.len), .big);
    try w.writeAll(bytes);
    if (bytes.len % 2 != 0) try w.writeByte(0);
}

fn unicodeTag(arena: std.mem.Allocator, w: *std.Io.Writer, id: i16, name: []const u8) !void {
    const units = try std.unicode.utf8ToUtf16LeAlloc(arena, name);
    try w.writeInt(i16, id, .big);
    try w.writeInt(u16, @intCast(2 + 2 * units.len), .big);
    try w.writeInt(u16, @intCast(units.len), .big);
    for (units) |unit| try w.writeInt(u16, std.mem.littleToNative(u16, unit), .big);
}

fn pascal(w: *std.Io.Writer, size: usize, name: []const u8) !void {
    const len = @min(size - 1, name.len);
    try w.writeByte(@intCast(len));
    try w.writeAll(name[0..len]);
    try w.splatByteAll(0, size - 1 - len);
}

const CatalogInfo = struct { cnid: u32, created: u32 };

fn catalogInfo(dir: std.Io.Dir, path: [:0]const u8) !CatalogInfo {
    var stat: std.c.Stat = undefined;
    if (std.c.fstatat(dir.handle, path, &stat, 0) != 0) return error.DmgAliasStatFailed;
    // The Alias Manager epoch is 1904-01-01, HFS+ dates have second precision.
    return .{ .cnid = @intCast(stat.ino), .created = @truncate(@as(u64, @intCast(stat.birthtimespec.sec + 2082844800))) };
}

pub fn background(arena: std.mem.Allocator, root: std.Io.Dir, volume: []const u8, name: []const u8) ![]const u8 {
    if (@import("builtin").os.tag != .macos) return error.UnsupportedHost;
    const relative = try std.fmt.allocPrintSentinel(arena, ".background/{s}", .{name}, 0);
    const vol = try catalogInfo(root, ".");
    const folder = try catalogInfo(root, ".background");
    const file = try catalogInfo(root, relative);
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.splatByteAll(0, 6); // application signature and record length
    try w.writeInt(u16, 2, .big);
    try w.writeInt(u16, 0, .big); // file alias
    try pascal(w, 28, volume);
    try w.writeInt(u32, vol.created, .big);
    try w.writeAll("H+\x00\x00"); // HFS+, local disk
    try w.writeInt(u32, folder.cnid, .big);
    try pascal(w, 64, name);
    try w.writeInt(u32, file.cnid, .big);
    try w.writeInt(u32, file.created, .big);
    try w.splatByteAll(0, 8); // creator and type
    try w.writeInt(i16, -1, .big);
    try w.writeInt(i16, -1, .big); // no relative directory levels
    try w.splatByteAll(0, 16); // volume attributes, filesystem ID and reserved
    try tag(w, 0, ".background");
    try tag(w, 16, &std.mem.toBytes(std.mem.nativeToBig(u64, @as(u64, vol.created) << 16)));
    try tag(w, 17, &std.mem.toBytes(std.mem.nativeToBig(u64, @as(u64, file.created) << 16)));
    try tag(w, 1, &std.mem.toBytes(std.mem.nativeToBig(u32, folder.cnid)));
    try tag(w, 2, try std.fmt.allocPrint(arena, "{s}:.background:\x00{s}", .{ volume, name }));
    try unicodeTag(arena, w, 14, name);
    try unicodeTag(arena, w, 15, volume);
    try tag(w, 18, try std.mem.concat(arena, u8, &.{ "/", relative }));
    // Without a volume path, the system bookmark resolver can return the
    // parent directory. Use the normal mount location as a portable hint.
    try tag(w, 19, try std.mem.concat(arena, u8, &.{ "/Volumes/", volume }));
    try tag(w, -1, "");
    const bytes = out.written();
    std.mem.writeInt(u16, bytes[4..6], @intCast(bytes.len), .big);
    return bytes;
}
