//! Bulk-load Finder records into a Bud1 buddy file. Pages are 4 KiB;
//! internal nodes own their separator records, just like the leaves.
const std = @import("std");

pub const Record = struct {
    name: []const u8,
    code: *const [4]u8,
    kind: enum { blob, type, long },
    data: []const u8,

    fn less(locale: ?*anyopaque, a: Record, b: Record) bool {
        var left = (std.unicode.Utf8View.initUnchecked(a.name)).iterator();
        var right = (std.unicode.Utf8View.initUnchecked(b.name)).iterator();
        while (left.nextCodepoint()) |l| {
            const r = right.nextCodepoint() orelse return false;
            const x = lower(locale, l);
            const y = lower(locale, r);
            if (x != y) return x < y;
        }
        return right.nextCodepoint() != null or std.mem.lessThan(u8, a.code, b.code);
    }

    fn encode(self: Record, arena: std.mem.Allocator) ![]const u8 {
        const units = try std.unicode.utf8ToUtf16LeAlloc(arena, self.name);
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        try w.writeInt(u32, @intCast(units.len), .big);
        for (units) |unit| try w.writeInt(u16, std.mem.littleToNative(u16, unit), .big);
        try w.writeAll(self.code);
        try w.writeAll(@tagName(self.kind));
        if (self.kind == .blob) try w.writeInt(u32, @intCast(self.data.len), .big);
        try w.writeAll(self.data);
        return out.written();
    }
};

const macos = @import("builtin").os.tag == .macos;
extern "c" fn newlocale(mask: c_int, name: [*:0]const u8, base: ?*anyopaque) ?*anyopaque;
extern "c" fn freelocale(locale: *anyopaque) void;
extern "c" fn towlower_l(code: i32, locale: *anyopaque) i32;

fn lower(locale: ?*anyopaque, code: u21) u21 {
    if (code < 128) return std.ascii.toLower(@intCast(code));
    if (macos) return @intCast(towlower_l(code, locale.?));
    return code;
}

const page_size = 4096;
const Page = [page_size]u8;
const Branch = struct { left_child: u32 = 0, record: []const u8 };

fn buildLevel(arena: std.mem.Allocator, pages: *std.ArrayList(*Page), branches: []const Branch, right_child: u32, depth: *u32) !u32 {
    var promoted: std.ArrayList(Branch) = .empty;
    const pointer_size: usize = if (right_child == 0) 0 else 4;
    var start: usize = 0;
    while (true) {
        const page = try arena.create(Page);
        @memset(page, 0);
        try pages.append(arena, page);
        const node_id: u32 = @intCast(1 + pages.items.len); // IDs 0 and 1 are allocator metadata and DSDB.
        var w = std.Io.Writer.fixed(page);
        w.end = 8;
        var i = start;
        while (i < branches.len) : (i += 1) {
            const branch = branches[i];
            if (branch.record.len + pointer_size > page_size - 8) return error.DmgLayoutRecordTooLarge;
            if (w.end + branch.record.len + pointer_size > page_size) break;
            if (pointer_size != 0) try w.writeInt(u32, branch.left_child, .big);
            try w.writeAll(branch.record);
        }
        std.mem.writeInt(u32, page[0..4], if (i == branches.len) right_child else branches[i].left_child, .big);
        std.mem.writeInt(u32, page[4..8], @intCast(i - start), .big);
        if (i == branches.len) {
            if (promoted.items.len == 0) return node_id;
            depth.* += 1;
            return buildLevel(arena, pages, promoted.items, node_id, depth);
        }
        try promoted.append(arena, .{ .left_child = node_id, .record = branches[i].record });
        start = i + 1;
    }
}

pub fn encode(arena: std.mem.Allocator, records: []Record) ![]const u8 {
    for (records) |record| if (!std.unicode.utf8ValidateSlice(record.name)) return error.InvalidUtf8;
    // HFS+ names sort case-insensitively, independent of the build shell's locale.
    const locale: ?*anyopaque = if (macos) newlocale(2, "en_US.UTF-8", null) orelse return error.DmgLocaleUnavailable else null;
    defer if (macos) freelocale(locale.?);
    std.mem.sort(Record, records, locale, Record.less);
    const branches = try arena.alloc(Branch, records.len);
    for (records, branches) |record, *branch| branch.* = .{ .record = try record.encode(arena) };
    var pages: std.ArrayList(*Page) = .empty;
    var depth: u32 = 0;
    const root = try buildLevel(arena, &pages, branches, 0, &depth);

    // Buddy addresses are relative to byte 4. Reserve the first 32 bytes
    // for the header, the next 32 for DSDB, and [2048,4096) for the TOC.
    const end: u32 = @intCast(page_size * (pages.items.len + 1));
    const bytes = try arena.alloc(u8, 4 + end);
    @memset(bytes, 0);
    var header = std.Io.Writer.fixed(bytes);
    try header.writeInt(u32, 1, .big);
    try header.writeAll("Bud1");
    for ([_]u32{ 2048, 2048, 2048 }) |v| try header.writeInt(u32, v, .big);

    var super = std.Io.Writer.fixed(bytes[4 + 32 ..][0..32]);
    for ([_]u32{ root, depth, @intCast(records.len), @intCast(pages.items.len), page_size }) |v| try super.writeInt(u32, v, .big);

    var toc = std.Io.Writer.fixed(bytes[4 + 2048 ..][0..2048]);
    try toc.writeInt(u32, @intCast(pages.items.len + 2), .big);
    try toc.writeInt(u32, 0, .big);
    try toc.writeInt(u32, 2048 | 11, .big);
    try toc.writeInt(u32, 32 | 5, .big);
    for (pages.items, 1..) |page, index| {
        const offset = index * page_size;
        try toc.writeInt(u32, @intCast(offset | 12), .big);
        @memcpy(bytes[4 + offset ..][0..page_size], page);
    }
    // Offset table is padded to 256 IDs (64 manifest items fit well within it).
    toc.end = 8 + 256 * 4;
    try toc.writeInt(u32, 1, .big);
    try toc.writeAll("\x04DSDB");
    try toc.writeInt(u32, 1, .big);

    // One free buddy at each unoccupied order between the header and TOC,
    // then the aligned blocks covering the unused tail of the 2 GiB space.
    var tail = end;
    for (0..32) |order| {
        const size = @as(u32, 1) << @intCast(order);
        const gap = order >= 6 and order <= 10;
        const trailing = order >= 12 and order < 31 and tail & size != 0;
        try toc.writeInt(u32, @intFromBool(gap or trailing), .big);
        if (gap) try toc.writeInt(u32, size, .big);
        if (trailing) {
            try toc.writeInt(u32, tail, .big);
            tail += size;
        }
    }
    return bytes;
}
