//! Binary plist v0 for Finder's flat view-settings dictionaries. Keys and
//! string-valued settings are ASCII. Background aliases are opaque data.
const std = @import("std");

pub const Entry = struct {
    key: []const u8,
    value: union(enum) { boolean: bool, integer: u8, real: f64, string: []const u8, data: []const u8 },
};

fn marker(w: *std.Io.Writer, kind: u8, count: usize) !void {
    if (count < 15) return w.writeByte(kind | @as(u8, @intCast(count)));
    try w.writeByte(kind | 15);
    try w.writeByte(0x12); // An extended count is itself an integer object.
    try w.writeInt(u32, @intCast(count), .big);
}

pub fn dictionary(arena: std.mem.Allocator, entries: []const Entry) ![]const u8 {
    const count = 1 + 2 * entries.len;
    std.debug.assert(count <= 256);
    const offsets = try arena.alloc(u32, count);
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("bplist00");

    // Object 0 is the dictionary, followed by all keys then all values.
    offsets[0] = 8;
    try marker(w, 0xd0, entries.len);
    for (1..count) |i| try w.writeByte(@intCast(i));
    for (entries, 1..) |entry, index| {
        offsets[index] = @intCast(w.end);
        try marker(w, 0x50, entry.key.len);
        try w.writeAll(entry.key);
    }
    for (entries, 1 + entries.len..) |entry, index| {
        offsets[index] = @intCast(w.end);
        switch (entry.value) {
            .boolean => |v| try w.writeByte(if (v) 9 else 8),
            .integer => |v| try w.writeAll(&.{ 0x10, v }),
            .real => |v| {
                try w.writeByte(0x23);
                try w.writeInt(u64, @bitCast(v), .big);
            },
            .string, .data => |bytes| {
                try marker(w, if (entry.value == .string) 0x50 else 0x40, bytes.len);
                try w.writeAll(bytes);
            },
        }
    }

    const table_start = w.end;
    for (offsets) |offset| try w.writeInt(u32, offset, .big);
    try w.writeAll(&.{ 0, 0, 0, 0, 0, 0, 4, 1 }); // offset width, object-reference width
    try w.writeInt(u64, count, .big);
    try w.writeInt(u64, 0, .big);
    try w.writeInt(u64, table_start, .big);
    return out.written();
}
