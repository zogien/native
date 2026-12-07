//! Read back the records and plist objects from the saved layout. This
//! reader only handles the record types the SDK writes.
const std = @import("std");
const manifest = @import("manifest.zig");
const plist = @import("dmg_plist.zig");

const Record = struct { name: []const u8, code: []const u8, data: []const u8 };
const Readback = struct {
    bytes: []const u8,
    offsets: []const u8,
    records: std.ArrayList(Record) = .empty,

    fn block(self: Readback, id: u32) std.Io.Reader {
        const addr = uint(self.offsets, 4 * id);
        return std.Io.Reader.fixed(self.bytes[(addr & ~@as(u32, 31)) + 4 ..]);
    }

    fn readNode(self: *Readback, arena: std.mem.Allocator, id: u32) anyerror!void {
        var r = self.block(id);
        const right = try r.takeInt(u32, .big);
        const count = try r.takeInt(u32, .big);
        for (0..count) |_| {
            if (right != 0) try self.readNode(arena, try r.takeInt(u32, .big));
            const units = try arena.alloc(u16, try r.takeInt(u32, .big));
            for (units) |*unit| unit.* = std.mem.nativeToLittle(u16, try r.takeInt(u16, .big));
            const name = try std.unicode.utf16LeToUtf8Alloc(arena, units);
            const code = try r.take(4);
            const kind = try r.take(4);
            const size = if (std.mem.eql(u8, kind, "blob")) try r.takeInt(u32, .big) else 4;
            try self.records.append(arena, .{ .name = name, .code = code, .data = try r.take(size) });
        }
        if (right != 0) try self.readNode(arena, right);
    }

    fn read(arena: std.mem.Allocator, bytes: []const u8) !Readback {
        try std.testing.expectEqualStrings("\x00\x00\x00\x01Bud1", bytes[0..8]);
        var toc = std.Io.Reader.fixed(bytes[4 + uint(bytes, 8) ..]);
        const blocks = try toc.takeInt(u32, .big);
        try toc.discardAll(4);
        const offsets = try toc.take(4 * std.mem.alignForward(u32, blocks, 256));
        try std.testing.expectEqual(1, try toc.takeInt(u32, .big));
        try std.testing.expectEqualStrings("\x04DSDB", try toc.take(5));
        var result: Readback = .{ .bytes = bytes, .offsets = offsets };
        var db = result.block(try toc.takeInt(u32, .big));
        try result.readNode(arena, try db.takeInt(u32, .big));
        try db.discardAll(4);
        try std.testing.expectEqual(try db.takeInt(u32, .big), result.records.items.len);
        return result;
    }

    fn find(self: Readback, name: []const u8, code: []const u8) ![]const u8 {
        for (self.records.items) |r| if (std.mem.eql(u8, r.name, name) and std.mem.eql(u8, r.code, code)) return r.data;
        return error.MissingRecord;
    }
};

fn uint(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .big);
}

const Dictionary = struct {
    bytes: []const u8,
    offsets: []const u8,
    keys: []const u8,
    values: []const u8,

    fn init(bytes: []const u8) !Dictionary {
        try std.testing.expectEqualStrings("bplist00", bytes[0..8]);
        const trailer = bytes[bytes.len - 32 ..];
        const table = std.mem.readInt(u64, trailer[24..32], .big);
        var r = std.Io.Reader.fixed(bytes[uint(bytes, table)..]);
        const count = try length(&r, 0xd0);
        return .{ .bytes = bytes, .offsets = bytes[table..], .keys = try r.take(count), .values = try r.take(count) };
    }

    fn length(r: *std.Io.Reader, kind: u8) !usize {
        const marker = try r.takeByte();
        try std.testing.expectEqual(kind, marker & 0xf0);
        if (marker & 15 != 15) return marker & 15;
        const width = try r.takeByte();
        return r.takeVarInt(usize, .big, @as(usize, 1) << @intCast(width & 15));
    }

    fn expect(self: Dictionary, key: []const u8, value: @FieldType(plist.Entry, "value")) !void {
        for (self.keys, self.values) |k, v| {
            var name = std.Io.Reader.fixed(self.bytes[uint(self.offsets, 4 * @as(usize, k))..]);
            if (!std.mem.eql(u8, key, try name.take(try length(&name, 0x50)))) continue;
            var r = std.Io.Reader.fixed(self.bytes[uint(self.offsets, 4 * @as(usize, v))..]);
            switch (value) {
                .boolean => |b| try std.testing.expectEqual(@as(u8, if (b) 9 else 8), try r.takeByte()),
                .integer => |n| {
                    try std.testing.expectEqual(0x10, try r.takeByte());
                    try std.testing.expectEqual(n, try r.takeByte());
                },
                .real => |n| {
                    try std.testing.expectEqual(0x23, try r.takeByte());
                    try std.testing.expectEqual(n, @as(f64, @bitCast(try r.takeInt(u64, .big))));
                },
                .string, .data => |bytes| try std.testing.expectEqualSlices(u8, bytes, try r.take(try length(&r, if (value == .data) 0x40 else 0x50))),
            }
            return;
        }
        return error.MissingPlistKey;
    }
};

pub const Position = struct { []const u8, u16, u16 };

pub fn check(comptime encode: anytype, dmg: manifest.DmgMetadata, app: []const u8, picture: []const u8, positions: []const Position) !void {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".DS_Store", .data = try encode(arena, dmg, app, picture, 1080) });
    const bytes = try tmp.dir.readFileAlloc(std.testing.io, ".DS_Store", arena, .unlimited);
    const saved = try Readback.read(arena, bytes);
    try std.testing.expectEqual(positions.len + 4, saved.records.items.len);
    try std.testing.expectEqualStrings("icnv", try saved.find(".", "icvl"));
    try std.testing.expectEqual(1, uint(try saved.find(".", "vSrn"), 0));
    const window = try Dictionary.init(try saved.find(".", "bwsp"));
    try window.expect("WindowBounds", .{ .string = try std.fmt.allocPrint(arena, "{{{{100, {d}}}, {{{d}, {d}}}}}", .{ 944 - dmg.window_height, dmg.window_width, dmg.window_height + 36 }) });
    for ([_][]const u8{ "ShowToolbar", "ShowStatusBar", "ShowPathbar", "ShowSidebar" }) |key| try window.expect(key, .{ .boolean = false });
    const view = try Dictionary.init(try saved.find(".", "icvp"));
    try view.expect("backgroundImageAlias", .{ .data = picture });
    try view.expect("backgroundType", .{ .integer = 2 });
    for ([_][]const u8{ "backgroundColorRed", "backgroundColorGreen", "backgroundColorBlue" }) |key| {
        try view.expect(key, .{ .real = 1 });
    }
    try view.expect("iconSize", .{ .real = @floatFromInt(dmg.icon_size) });
    try view.expect("textSize", .{ .real = 13 });
    try view.expect("labelOnBottom", .{ .boolean = true });
    try view.expect("arrangeBy", .{ .string = "none" });
    for (positions) |pos| {
        const loc = try saved.find(pos[0], "Iloc");
        try std.testing.expectEqual(pos[1], uint(loc, 0));
        try std.testing.expectEqual(pos[2], uint(loc, 4));
    }
}
