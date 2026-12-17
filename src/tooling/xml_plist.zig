//! Read one XML property-list dictionary. Keep the root entries as
//! source bytes for packaging and index decoded keys and string values.
//! The caller's arena owns all parser allocations and the input stays live.
const std = @import("std");

const KeyMap = std.StringArrayHashMapUnmanaged(?[]const u8);

pub const Dictionary = struct {
    keys: KeyMap = .empty,
    entries: []const u8 = "",

    /// Missing keys and non-string values both return null.
    pub fn getString(self: Dictionary, key: []const u8) ?[]const u8 {
        return self.keys.get(key) orelse null;
    }
};

const ParseError = error{ InvalidPlist, BinaryPlist, DuplicatePlistKey, OutOfMemory };
const whitespace = " \t\r\n";

pub fn parse(arena: std.mem.Allocator, input: []const u8) ParseError!Dictionary {
    if (std.mem.startsWith(u8, input, "bplist")) return error.BinaryPlist;
    const little = std.mem.startsWith(u8, input, "\xff\xfe") or std.mem.startsWith(u8, input, "<\x00");
    const big = std.mem.startsWith(u8, input, "\xfe\xff") or std.mem.startsWith(u8, input, "\x00<");
    const xml = if (little or big) decoded: {
        if (input.len % 2 != 0) return error.InvalidPlist;
        const units = try arena.alloc(u16, input.len / 2);
        for (units, 0..) |*unit, i| {
            const cp = std.mem.readInt(u16, input[i * 2 ..][0..2], if (little) .little else .big);
            unit.* = std.mem.nativeToLittle(u16, cp);
        }
        break :decoded std.unicode.utf16LeToUtf8Alloc(arena, units) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidPlist,
        };
    } else input;
    const utf8 = std.unicode.Utf8View.init(xml) catch return error.InvalidPlist;
    var chars = utf8.iterator();
    while (chars.nextCodepoint()) |cp| if (!xmlChar(cp)) return error.InvalidPlist;

    var r: Reader = .{ .rest = xml, .arena = arena };
    _ = r.eat("\xef\xbb\xbf");
    if (r.eat("<?xml")) {
        if (!r.spaces() or !std.mem.eql(u8, try r.attribute("version"), "1.0")) return error.InvalidPlist;
        if (r.spaces() and r.starts("encoding")) {
            const encoding = try r.attribute("encoding");
            const expected = if (little) "UTF-16LE" else if (big) "UTF-16BE" else "UTF-8";
            if (!std.ascii.eqlIgnoreCase(encoding, expected) and
                !((little or big) and std.ascii.eqlIgnoreCase(encoding, "UTF-16"))) return error.InvalidPlist;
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
            if (self.eat("<!--")) {
                try self.comment();
            } else if (self.eat("<?")) {
                try self.instruction();
            } else return;
        }
    }

    fn instruction(self: *Reader) !void {
        const body = try self.through("?>");
        const name = body[0 .. std.mem.indexOfAny(u8, body, whitespace) orelse body.len];
        if (name.len == 0 or std.ascii.eqlIgnoreCase(name, "xml")) return error.InvalidPlist;
        for (name, 0..) |ch, i| {
            if (std.ascii.isAlphabetic(ch) or ch >= 0x80 or ch == '_' or ch == ':') continue;
            if (i == 0 or !(std.ascii.isDigit(ch) or ch == '-' or ch == '.')) return error.InvalidPlist;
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

    fn dictionary(self: *Reader, keys: *KeyMap, depth: usize) ParseError!void {
        while (true) {
            try self.trivia();
            if (self.starts("</dict")) return;
            try self.require("<key");
            const name = if (try self.endOpeningTag()) "" else try self.readText("key");
            const entry = try keys.getOrPut(self.arena, name);
            if (entry.found_existing) return error.DuplicatePlistKey;
            try self.trivia();
            entry.value_ptr.* = try self.value(depth + 1);
        }
    }

    fn value(self: *Reader, depth: usize) ParseError!?[]const u8 {
        if (depth > 128) return error.InvalidPlist;
        if (self.eat("<dict")) {
            if (try self.endOpeningTag()) return null;
            var keys: KeyMap = .empty;
            try self.dictionary(&keys, depth);
            try self.close("dict");
            return null;
        }
        if (self.eat("<array")) {
            if (try self.endOpeningTag()) return null;
            while (true) {
                try self.trivia();
                if (self.starts("</array")) break;
                _ = try self.value(depth + 1);
            }
            try self.close("array");
            return null;
        }
        if (self.eat("<integer")) {
            try self.integer();
            return null;
        }
        inline for (.{ "string", "real" }) |tag| {
            if (self.eat("<" ++ tag)) {
                const decoded = if (try self.endOpeningTag()) "" else try self.readText(tag);
                if (comptime std.mem.eql(u8, tag, "string")) return decoded;
                try validateReal(decoded);
                return null;
            }
        }
        inline for (.{ "true", "false", "date", "data" }) |tag| {
            if (self.eat("<" ++ tag)) {
                const raw = if (try self.endOpeningTag()) "" else contents: {
                    const bytes = std.mem.sliceTo(self.rest, '<');
                    self.rest = self.rest[bytes.len..];
                    try self.close(tag);
                    break :contents bytes;
                };
                if (comptime std.mem.eql(u8, tag, "date")) {
                    const pattern = "dddd-dd-ddTdd:dd:ddZ";
                    if (raw.len != pattern.len) return error.InvalidPlist;
                    for (raw, pattern) |c, p| if (!(if (p == 'd') std.ascii.isDigit(c) else c == p)) return error.InvalidPlist;
                } else if (comptime std.mem.eql(u8, tag, "data")) {
                    const decoder = std.base64.standard.decoderWithIgnore(whitespace);
                    _ = decoder.decode(try self.arena.alloc(u8, decoder.calcSizeUpperBound(raw.len)), raw) catch return error.InvalidPlist;
                } else if (raw.len != 0) return error.InvalidPlist;
                return null;
            }
        }
        return error.InvalidPlist;
    }

    fn integer(self: *Reader) ParseError!void {
        if (try self.endOpeningTag()) return error.InvalidPlist;
        // CFPropertyList reads ASCII digits directly from the XML. It skips
        // whitespace before the sign and digits, then expects the closing tag.
        _ = self.spaces();
        const negative = self.eat("-");
        if (negative or self.eat("+")) _ = self.spaces();
        const hex = self.eat("0x") or self.eat("0X");
        const digits = std.mem.sliceTo(self.rest, '<');
        if (std.mem.indexOfScalar(u8, digits, '_') != null) return error.InvalidPlist;
        const magnitude = std.fmt.parseUnsigned(u64, digits, if (hex) 16 else 10) catch return error.InvalidPlist;
        if (negative and magnitude > @abs(std.math.minInt(i64))) return error.InvalidPlist;
        self.rest = self.rest[digits.len..];
        try self.close("integer");
    }

    fn readText(self: *Reader, comptime tag: []const u8) ParseError![]const u8 {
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
            } else if (self.eat("<![CDATA[")) {
                const data = try self.through("]]>");
                var lines = std.mem.splitScalar(u8, data, '\r');
                try out.appendSlice(self.arena, lines.first());
                while (lines.next()) |line| {
                    try out.append(self.arena, '\n');
                    try out.appendSlice(self.arena, if (std.mem.startsWith(u8, line, "\n")) line[1..] else line);
                }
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

fn validateReal(value: []const u8) !void {
    // CoreFoundation recognizes these literals only when they occupy the whole value.
    for ([_][]const u8{ "nan", "inf", "+inf", "-inf", "infinity", "+infinity", "-infinity" }) |literal| {
        if (std.ascii.eqlIgnoreCase(value, literal)) return;
    }
    const decimal = std.mem.trimStart(u8, value, whitespace);
    for (decimal) |c| switch (c) {
        '0'...'9', '.', '-', '+', 'e', 'E' => {},
        else => return error.InvalidPlist,
    };
    _ = std.fmt.parseFloat(f64, decimal) catch return error.InvalidPlist;
}

// The macOS packaging test also lints the generated Info.plist for each entry.
pub const accepted_scalar_entries = [_][]const u8{
    "<key><![CDATA[A&B]]></key><true/>",
    "<key>A&amp;B&#67;</key><true/>",
    "<key>S</key><string>a<![CDATA[<b>]]>c</string>",
    "<key>R</key><real>  1.5</real>",
    "<key>R</key><real>1&#46;5</real>",
    "<key>R</key><real><![CDATA[1.5]]></real>",
    "<key>R</key><real>nan</real>",
    "<key>R</key><real>NaN</real>",
    "<key>R</key><real>+infinity</real>",
    "<key>R</key><real>inf</real>",
    "<key>R</key><real>-inf</real>",
    "<key>R</key><real>1e3</real>",
    "<key>R</key><real>.5</real>",
    "<key>R</key><real>1.</real>",
    "<key>T</key><true></true>",
    "<key>F</key><false></false>",
    "<key>B</key><data>\n\tQQ==\n\t</data>",
    "<key>D</key><date>2026-01-01T00:00:00Z</date>",
    "<key>S</key><string/>",
    "<key/><true/>",
    "<key>A</key><!-- --><?pi?><array><!-- c --><?pi x?><false/></array>",
};

test "scalar markup and whitespace follow each plist value type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const format = "<plist version=\"1.0\"><dict>{s}</dict></plist>";
    for (accepted_scalar_entries) |entry| {
        const parsed = try parse(a, try std.fmt.allocPrint(a, format, .{entry}));
        try std.testing.expectEqualStrings(entry, parsed.entries);
    }
    for ([_][]const u8{
        "<key>A</key><string>x<!-- c --></string>",
        "<key>A<!-- c --></key><true/>",
        "<key>K<?pi?></key><true/>",
        "<key>S</key><string>a<?pi x?>c</string>",
        "<key>F</key><true><!----></true>",
        "<key>F</key><false><![CDATA[]]></false>",
        "<key>T</key><true> </true>",
        "<key>D</key><date>\n  2026-01-01T00:00:00Z\n</date>",
        "<key>D</key><date>2026-01-01T00:00:00&#90;</date>",
        "<key>D</key><date><![CDATA[2026-01-01T00:00:00Z]]></date>",
        "<key>D</key><date>2026-01-01T00:00:00Z<!----></date>",
        "<key>D</key><date/>",
        "<key>B</key><data><!-- c -->QQ==</data>",
        "<key>B</key><data><![CDATA[QQ==]]></data>",
        "<key>B</key><data>QQ==<?pi?></data>",
        "<key>B</key><data>QQ&#61;&#61;</data>",
        "<key>R</key><real>1.5\n</real>",
        "<key>R</key><real>-nan</real>",
        "<key>R</key><real>+nan</real>",
        "<key>R</key><real> inf</real>",
        "<key>R</key><real>1e</real>",
        "<key>R</key><real>1<!-- c -->.5</real>",
        "<key>R</key><real>1<?pi?>.5</real>",
    }) |entry| {
        try std.testing.expectError(error.InvalidPlist, parse(a, try std.fmt.allocPrint(a, format, .{entry})));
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

test "integer validation uses the bytes preserved in the plist" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const format = "<plist><dict><key>QAProbe</key><integer>{s}</integer></dict></plist>";
    for ([_][]const u8{ "\n  7\n", "7 ", "7\t", "7\r", "&#55;", "<![CDATA[7]]>", "7<!--comment-->", "1_0", "-9223372036854775809", "18446744073709551616" }) |invalid| {
        try std.testing.expectError(error.InvalidPlist, parse(a, try std.fmt.allocPrint(a, format, .{invalid})));
    }
    for ([_][]const u8{ "\n  7", "+0007", "-\t0X2a", "-9223372036854775808", "18446744073709551615" }) |valid| {
        const plist = try parse(a, try std.fmt.allocPrint(a, format, .{valid}));
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "<key>QAProbe</key><integer>{s}</integer>", .{valid}), plist.entries);
    }
}

test "XML plist keys and values survive canonical encoding and XML syntax" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "\u{feff}<?xml version='1.0' encoding='UTF-16'?><?app test?><plist><dict>\n" ++
        "<key><![CDATA[A&B]]></key><!-- keep --><array><data>QQ==</data><date>2026-01-01T00:00:00Z</date><real>3.5</real></array></dict></plist>";
    const utf16 = try std.unicode.utf8ToUtf16LeAlloc(a, source);
    const dict = try parse(a, std.mem.sliceAsBytes(utf16));
    try std.testing.expect(dict.keys.contains("A&B"));
    try std.testing.expect(std.mem.indexOf(u8, dict.entries, "<!-- keep -->") != null);

    for ([_][]const u8{ "<integer>1_0</integer>", "<true> </true>", "<real>0x1p1</real>", "<string>&#0;</string>", "<dict><key>x</key><true/><key>x</key><true/></dict>" }, 0..) |entry, i| {
        const xml = try std.fmt.allocPrint(a, "<plist><dict><key>a</key>{s}</dict></plist>", .{entry});
        try std.testing.expectError(if (i == 4) error.DuplicatePlistKey else error.InvalidPlist, parse(a, xml));
    }
}
