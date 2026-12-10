//! Read one UTF-8 XML property-list dictionary. Keep the root entries as
//! source bytes for packaging and index decoded keys for conflict detection.
//! The caller's arena owns all parser allocations and the input stays live.
const std = @import("std");

pub const Dictionary = struct {
    keys: std.StringArrayHashMapUnmanaged(void) = .empty,
    entries: []const u8 = "",
};

const ParseError = error{ InvalidPlist, BinaryPlist, DuplicatePlistKey, OutOfMemory };
const whitespace = " \t\r\n";

pub fn parse(arena: std.mem.Allocator, xml: []const u8) ParseError!Dictionary {
    if (std.mem.startsWith(u8, xml, "bplist")) return error.BinaryPlist;
    const utf8 = std.unicode.Utf8View.init(xml) catch return error.InvalidPlist;
    var chars = utf8.iterator();
    while (chars.nextCodepoint()) |cp| if (!xmlChar(cp)) return error.InvalidPlist;

    var r: Reader = .{ .rest = xml, .arena = arena };
    _ = r.eat("\xef\xbb\xbf");
    if (r.eat("<?xml")) {
        if (!r.spaces() or !std.mem.eql(u8, try r.attribute("version"), "1.0")) return error.InvalidPlist;
        if (r.spaces() and r.starts("encoding")) {
            if (!std.ascii.eqlIgnoreCase(try r.attribute("encoding"), "UTF-8")) return error.InvalidPlist;
            _ = r.spaces();
        }
        if (r.starts("standalone")) {
            const flag = try r.attribute("standalone");
            if (!std.mem.eql(u8, flag, "yes") and !std.mem.eql(u8, flag, "no")) return error.InvalidPlist;
            _ = r.spaces();
        }
        try r.require("?>");
    }
    try r.trivia();
    if (r.eat("<!DOCTYPE")) {
        if (!r.spaces()) return error.InvalidPlist;
        try r.require("plist");
        if (r.spaces()) {
            if (r.eat("PUBLIC")) {
                if (!r.spaces()) return error.InvalidPlist;
                _ = try r.quoted();
                if (!r.spaces()) return error.InvalidPlist;
                _ = try r.quoted();
            } else if (r.eat("SYSTEM")) {
                if (!r.spaces()) return error.InvalidPlist;
                _ = try r.quoted();
            }
            _ = r.spaces();
        }
        try r.require(">");
        try r.trivia();
    }
    try r.require("<plist");
    if (r.spaces() and !r.starts(">")) {
        if (!std.mem.eql(u8, try r.attribute("version"), "1.0")) return error.InvalidPlist;
        _ = r.spaces();
    }
    try r.require(">");
    try r.trivia();
    try r.require("<dict");
    var result: Dictionary = .{};
    if (!try r.endOpeningTag()) {
        const start = r.rest;
        try r.dictionary(&result.keys, 0);
        result.entries = start[0 .. start.len - r.rest.len];
        try r.close("dict");
    }
    try r.trivia();
    try r.close("plist");
    try r.trivia();
    if (r.rest.len != 0) return error.InvalidPlist;
    return result;
}

fn xmlChar(cp: u21) bool {
    return switch (cp) {
        9, 10, 13, 0x20...0xd7ff, 0xe000...0xfffd, 0x10000...0x10ffff => true,
        else => false,
    };
}

const Reader = struct {
    rest: []const u8,
    arena: std.mem.Allocator,

    fn starts(self: Reader, token: []const u8) bool {
        return std.mem.startsWith(u8, self.rest, token);
    }

    fn eat(self: *Reader, token: []const u8) bool {
        if (!self.starts(token)) return false;
        self.rest = self.rest[token.len..];
        return true;
    }

    fn require(self: *Reader, token: []const u8) !void {
        if (!self.eat(token)) return error.InvalidPlist;
    }

    fn spaces(self: *Reader) bool {
        const old = self.rest.len;
        self.rest = std.mem.trimStart(u8, self.rest, whitespace);
        return self.rest.len != old;
    }

    fn through(self: *Reader, end: []const u8) ![]const u8 {
        const index = std.mem.indexOf(u8, self.rest, end) orelse return error.InvalidPlist;
        const text = self.rest[0..index];
        self.rest = self.rest[index + end.len ..];
        return text;
    }

    fn quoted(self: *Reader) ![]const u8 {
        if (self.eat("\"")) return self.through("\"");
        try self.require("'");
        return self.through("'");
    }

    fn attribute(self: *Reader, name: []const u8) ![]const u8 {
        try self.require(name);
        _ = self.spaces();
        try self.require("=");
        _ = self.spaces();
        return self.quoted();
    }

    fn comment(self: *Reader) !void {
        _ = try self.through("--");
        try self.require(">");
    }

    fn trivia(self: *Reader) !void {
        while (true) {
            _ = self.spaces();
            if (!self.eat("<!--")) return;
            try self.comment();
        }
    }

    fn endOpeningTag(self: *Reader) !bool {
        _ = self.spaces();
        if (self.eat("/>")) return true;
        try self.require(">");
        return false;
    }

    fn close(self: *Reader, comptime tag: []const u8) !void {
        try self.require("</" ++ tag);
        _ = self.spaces();
        try self.require(">");
    }

    fn dictionary(self: *Reader, keys: *std.StringArrayHashMapUnmanaged(void), depth: usize) ParseError!void {
        while (true) {
            try self.trivia();
            if (self.starts("</dict")) return;
            try self.require("<key");
            const name = if (try self.endOpeningTag()) "" else try self.scalar("key");
            if ((try keys.getOrPut(self.arena, name)).found_existing) return error.DuplicatePlistKey;
            try self.trivia();
            try self.value(depth + 1);
        }
    }

    fn value(self: *Reader, depth: usize) ParseError!void {
        if (depth > 128) return error.InvalidPlist;
        if (self.eat("<dict")) {
            if (try self.endOpeningTag()) return;
            var keys: std.StringArrayHashMapUnmanaged(void) = .empty;
            try self.dictionary(&keys, depth);
            return self.close("dict");
        }
        if (self.eat("<array")) {
            if (try self.endOpeningTag()) return;
            while (true) {
                try self.trivia();
                if (self.starts("</array")) return self.close("array");
                try self.value(depth + 1);
            }
        }
        inline for (.{ "true", "false", "string", "data", "integer", "real", "date" }) |tag| {
            if (self.eat("<" ++ tag)) {
                const text = if (try self.endOpeningTag()) "" else try self.scalar(tag);
                return validateScalar(tag, text, self.arena);
            }
        }
        return error.InvalidPlist;
    }

    fn scalar(self: *Reader, comptime tag: []const u8) ParseError![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            const end = std.mem.indexOfAny(u8, self.rest, "<&\r") orelse return error.InvalidPlist;
            const chunk = self.rest[0..end];
            if (std.mem.indexOf(u8, chunk, "]]>") != null) return error.InvalidPlist;
            self.rest = self.rest[end..];
            if (self.starts("</")) {
                try self.close(tag);
                if (out.items.len == 0) return chunk;
                try out.appendSlice(self.arena, chunk);
                return out.items;
            }
            try out.appendSlice(self.arena, chunk);
            if (self.eat("&")) {
                const cp = try entity(try self.through(";"));
                var bytes: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &bytes) catch return error.InvalidPlist;
                try out.appendSlice(self.arena, bytes[0..len]);
            } else if (self.eat("<!--")) {
                try self.comment();
            } else if (self.eat("<![CDATA[")) {
                const data = try self.through("]]>");
                try out.appendSlice(self.arena, data);
            } else if (self.eat("\r")) {
                _ = self.eat("\n");
                try out.append(self.arena, '\n');
            } else return error.InvalidPlist;
        }
    }
};

fn entity(name: []const u8) !u21 {
    inline for (.{ "amp", "lt", "gt", "quot", "apos" }, "&<>\"'") |word, char| {
        if (std.mem.eql(u8, name, word)) return char;
    }
    if (!std.mem.startsWith(u8, name, "#")) return error.InvalidPlist;
    const hex = std.mem.startsWith(u8, name, "#x");
    const digits = name[if (hex) @as(usize, 2) else 1..];
    for (digits) |c| if (!(if (hex) std.ascii.isHex(c) else std.ascii.isDigit(c))) return error.InvalidPlist;
    const cp = std.fmt.parseInt(u21, digits, if (hex) 16 else 10) catch return error.InvalidPlist;
    if (!xmlChar(cp)) return error.InvalidPlist;
    return cp;
}

fn validateScalar(comptime tag: []const u8, value: []const u8, arena: std.mem.Allocator) !void {
    const text = std.mem.trim(u8, value, whitespace);
    if (comptime std.mem.eql(u8, tag, "integer")) {
        const base: u8 = if (std.ascii.startsWithIgnoreCase(text, "0x")) 0 else 10;
        _ = std.fmt.parseInt(i128, text, base) catch return error.InvalidPlist;
    } else if (comptime std.mem.eql(u8, tag, "real")) {
        _ = std.fmt.parseFloat(f64, text) catch return error.InvalidPlist;
    } else if (comptime std.mem.eql(u8, tag, "date")) {
        const pattern = "dddd-dd-ddTdd:dd:ddZ";
        if (text.len != pattern.len) return error.InvalidPlist;
        for (text, pattern) |c, p| if (!(if (p == 'd') std.ascii.isDigit(c) else c == p)) return error.InvalidPlist;
    } else if (comptime std.mem.eql(u8, tag, "data")) {
        const decoder = std.base64.standard.decoderWithIgnore(whitespace);
        _ = decoder.decode(try arena.alloc(u8, decoder.calcSizeUpperBound(text.len)), text) catch return error.InvalidPlist;
    } else if (comptime !std.mem.eql(u8, tag, "string")) {
        if (text.len != 0) return error.InvalidPlist;
    }
}

test "codesign XML yields only top-level entitlement keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0"><dict><key>com.apple.security.cs.allow-jit</key><true/>
        \\<key>groups&amp;roles</key><array><dict><key>role</key><string>test</string></dict></array></dict></plist>
    ;
    const keys = (try parse(arena.allocator(), xml)).keys.keys();
    try std.testing.expectEqual(2, keys.len);
    try std.testing.expectEqualStrings("com.apple.security.cs.allow-jit", keys[0]);
    try std.testing.expectEqualStrings("groups&roles", keys[1]);
    for ([_][]const u8{ "<plist><dict/></plist>", "<plist><dict> </dict></plist>" }) |empty| {
        try std.testing.expectEqual(0, (try parse(arena.allocator(), empty)).keys.count());
    }
}

test "missing or malformed codesign output never returns partial keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "",
        "not XML",
        "<plist><dict><key>found</key><true/>",
        "<plist><dict><key>missing-value</key></dict></plist>",
        "<plist><dict><key>bad</key><array></dict></plist>",
        "<plist><dict><key>bad</key><string>&unknown;</string></dict></plist>",
        "<plist><dict/></plist>trailing",
    }) |xml| try std.testing.expectError(error.InvalidPlist, parse(arena.allocator(), xml));
}
