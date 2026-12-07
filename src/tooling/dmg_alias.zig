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
    var len = @min(size - 1, name.len);
    while (len < name.len and name[len] & 0xc0 == 0x80) len -= 1;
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

// Darwin's <sys/attr.h> packs a variable-length volume name after an
// attrreference_t. Its offset is relative to the reference, not the buffer.
const VolumeAttributes = extern struct {
    bitmap_count: u16 = 5,
    reserved: u16 = 0,
    common: u32 = 0,
    volume: u32 = 0x80002000, // ATTR_VOL_INFO | ATTR_VOL_NAME
    directory: u32 = 0,
    file: u32 = 0,
    fork: u32 = 0,
};
extern "c" fn fgetattrlist(fd: c_int, attrs: *const VolumeAttributes, buf: [*]u8, size: usize, options: c_uint) c_int;

fn mountedVolumeName(arena: std.mem.Allocator, root: std.Io.Dir) ![]const u8 {
    var bytes: [1024]u8 align(4) = undefined;
    if (fgetattrlist(root.handle, &.{}, &bytes, bytes.len, 0) != 0) return error.DmgVolumeNameUnavailable;
    const size = std.mem.readInt(u32, bytes[0..4], .little);
    const offset = std.mem.readInt(u32, bytes[4..8], .little);
    const len = std.mem.readInt(u32, bytes[8..12], .little); // Includes the terminating NUL.
    if (size > bytes.len or size < 12 or offset < 8 or offset > size - 4 or len < 2 or len > size - 4 - offset)
        return error.InvalidDmgVolumeName;
    return arena.dupe(u8, bytes[4 + offset ..][0 .. len - 1]);
}

pub fn background(arena: std.mem.Allocator, root: std.Io.Dir, name: []const u8) ![]const u8 {
    if (@import("builtin").os.tag != .macos) return error.UnsupportedHost;
    const relative = try std.fmt.allocPrintSentinel(arena, ".background/{s}", .{name}, 0);
    const volume = try mountedVolumeName(arena, root);
    const vol = try catalogInfo(root, ".");
    const folder = try catalogInfo(root, ".background");
    const file = try catalogInfo(root, relative);
    return encode(arena, volume, name, relative, vol, folder.cnid, file);
}

fn encode(arena: std.mem.Allocator, volume: []const u8, name: []const u8, relative: []const u8, vol: CatalogInfo, folder_cnid: u32, file: CatalogInfo) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.splatByteAll(0, 6); // application signature and record length
    try w.writeInt(u16, 2, .big);
    try w.writeInt(u16, 0, .big); // file alias
    try pascal(w, 28, volume);
    try w.writeInt(u32, vol.created, .big);
    try w.writeAll("H+\x00\x00"); // HFS+, local disk
    try w.writeInt(u32, folder_cnid, .big);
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
    try tag(w, 1, &std.mem.toBytes(std.mem.nativeToBig(u32, folder_cnid)));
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

test "HFS+ background alias stores catalog IDs, mount hint and full Unicode volume name" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const bytes = try encode(scratch.allocator(), "演示", "background.tiff", ".background/background.tiff", .{ .cnid = 2, .created = 1000 }, 27, .{ .cnid = 28, .created = 1001 });
    try std.testing.expectEqual(bytes.len, std.mem.readInt(u16, bytes[4..6], .big));
    try std.testing.expectEqual(2, std.mem.readInt(u16, bytes[6..8], .big));
    try std.testing.expectEqual(27, std.mem.readInt(u32, bytes[46..50], .big));
    try std.testing.expectEqual(28, std.mem.readInt(u32, bytes[114..118], .big));
    var tags = std.Io.Reader.fixed(bytes[150..]);
    var found: usize = 0;
    while (true) {
        const id = try tags.takeInt(i16, .big);
        const count = try tags.takeInt(u16, .big);
        const value = try tags.take(count);
        try tags.discardAll(count % 2);
        switch (id) {
            -1 => break,
            15 => try std.testing.expectEqualSlices(u8, "\x00\x02\x6f\x14\x79\x3a", value),
            18 => try std.testing.expectEqualStrings("/.background/background.tiff", value),
            19 => try std.testing.expectEqualStrings("/Volumes/演示", value),
            else => continue,
        }
        found += 1;
    }
    try std.testing.expectEqual(3, found);
}

test "legacy alias volume name truncates at a whole UTF-8 character" {
    var bytes: [28]u8 = undefined;
    var w = std.Io.Writer.fixed(&bytes);
    try pascal(&w, bytes.len, "A十个字符以上的中文卷名");
    try std.testing.expectEqualStrings("A十个字符以上的中", bytes[1..][0..bytes[0]]);
}
