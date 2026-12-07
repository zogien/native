const std = @import("std");

/// Read the XML plist emitted by codesign --display --entitlements - --xml.
/// Keys belong to the root dictionary. Nested dictionaries are entitlement
/// values. Return keys only after consuming the complete document.
pub fn parse(arena: std.mem.Allocator, xml: []const u8) ![]const []const u8 {
    if (!std.unicode.utf8ValidateSlice(xml)) return error.InvalidPlist;
    var reader: Reader = .{ .rest = xml };
    if (reader.eat("<?xml ")) _ = try reader.through("?>");
    if (reader.eat("<!DOCTYPE plist ")) _ = try reader.through(">");
    if (!reader.eat("<plist version=\"1.0\">") and !reader.eat("<plist>")) return error.InvalidPlist;
    var keys: std.ArrayList([]const u8) = .empty;
    if (reader.eat("<dict>")) {
        try reader.dictionary(arena, &keys, 0);
    } else if (!reader.eat("<dict/>")) return error.InvalidPlist;
    if (!reader.eat("</plist>") or reader.trim().len != 0) return error.InvalidPlist;
    return keys.items;
}

const Reader = struct {
    rest: []const u8,

    fn trim(self: *Reader) []const u8 {
        self.rest = std.mem.trimStart(u8, self.rest, " \t\r\n");
        return self.rest;
    }

    fn eat(self: *Reader, token: []const u8) bool {
        if (!std.mem.startsWith(u8, self.trim(), token)) return false;
        self.rest = self.rest[token.len..];
        return true;
    }

    fn through(self: *Reader, end: []const u8) ![]const u8 {
        const index = std.mem.indexOf(u8, self.rest, end) orelse return error.InvalidPlist;
        const text = self.rest[0..index];
        self.rest = self.rest[index + end.len ..];
        return text;
    }

    fn scalar(self: *Reader, arena: std.mem.Allocator, comptime tag: []const u8) ![]const u8 {
        const text = try self.through("</" ++ tag ++ ">");
        if (std.mem.indexOfScalar(u8, text, '<') != null) return error.InvalidPlist;
        return decodeText(arena, text);
    }

    fn dictionary(self: *Reader, arena: std.mem.Allocator, keys: ?*std.ArrayList([]const u8), depth: usize) ParseError!void {
        while (!self.eat("</dict>")) {
            if (!self.eat("<key>")) return error.InvalidPlist;
            const name = try self.scalar(arena, "key");
            if (keys) |list| try list.append(arena, name);
            try self.value(arena, depth + 1);
        }
    }

    fn value(self: *Reader, arena: std.mem.Allocator, depth: usize) ParseError!void {
        if (depth > 128) return error.InvalidPlist;
        if (self.eat("<dict>")) return self.dictionary(arena, null, depth);
        if (self.eat("<array>")) {
            while (!self.eat("</array>")) try self.value(arena, depth + 1);
            return;
        }
        inline for (.{ "true", "false", "dict", "array" }) |tag| {
            if (self.eat("<" ++ tag ++ "/>")) return;
        }
        inline for (.{ "string", "data", "integer", "real", "date" }) |tag| {
            if (self.eat("<" ++ tag ++ "/>")) return;
            if (self.eat("<" ++ tag ++ ">")) {
                _ = try self.scalar(arena, tag);
                return;
            }
        }
        return error.InvalidPlist;
    }
};

const ParseError = error{ InvalidPlist, OutOfMemory };

fn decodeText(arena: std.mem.Allocator, text: []const u8) ParseError![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '&') == null) return text;
    var decoded: std.ArrayList(u8) = .empty;
    var parts = std.mem.splitScalar(u8, text, '&');
    try decoded.appendSlice(arena, parts.first());
    while (parts.next()) |part| {
        const end = std.mem.indexOfScalar(u8, part, ';') orelse return error.InvalidPlist;
        const char: u8 = inline for (.{ "amp", "lt", "gt", "quot", "apos" }, "&<>\"'") |entity, char| {
            if (std.mem.eql(u8, part[0..end], entity)) break char;
        } else return error.InvalidPlist;
        try decoded.append(arena, char);
        try decoded.appendSlice(arena, part[end + 1 ..]);
    }
    return decoded.items;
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
    const keys = try parse(arena.allocator(), xml);
    try std.testing.expectEqual(2, keys.len);
    try std.testing.expectEqualStrings("com.apple.security.cs.allow-jit", keys[0]);
    try std.testing.expectEqualStrings("groups&roles", keys[1]);
    for ([_][]const u8{ "<plist><dict/></plist>", "<plist><dict> </dict></plist>" }) |empty| {
        try std.testing.expectEqual(0, (try parse(arena.allocator(), empty)).len);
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
