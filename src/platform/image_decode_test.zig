const std = @import("std");
const canvas = @import("canvas");
const DecodedImage = @import("types.zig").DecodedImage;

pub fn compareWorkers(comptime decode: anytype) !void {
    const width = 1500;
    const height = 1000;
    const pixels = try std.testing.allocator.alloc(u8, width * height * 4);
    defer std.testing.allocator.free(pixels);
    for (0..width * height) |i| {
        pixels[i * 4 ..][0..4].* = .{ @truncate(i), @truncate(i / width), @truncate(i / 7), 255 };
    }
    const png = try std.testing.allocator.alloc(u8, try canvas.png.encodedRgba8ByteLen(width, height));
    defer std.testing.allocator.free(png);
    var writer = std.Io.Writer.fixed(png);
    try canvas.png.writeRgba8(&writer, width, height, pixels);

    const baseline = try decode(null, writer.buffered(), pixels, width * height);
    try std.testing.expectEqual(width, baseline.width);
    try std.testing.expectEqual(height, baseline.height);

    const Worker = struct {
        result: anyerror!void = {},

        fn run(self: *@This(), encoded: []const u8, expected: DecodedImage) void {
            self.result = compare(encoded, expected);
        }

        fn compare(encoded: []const u8, expected: DecodedImage) !void {
            const scratch = try std.testing.allocator.alloc(u8, expected.rgba8.len);
            defer std.testing.allocator.free(scratch);
            for (0..3) |_| {
                const got = try decode(null, encoded, scratch, width * height);
                try std.testing.expectEqual(expected.width, got.width);
                try std.testing.expectEqual(expected.height, got.height);
                try std.testing.expectEqualSlices(u8, expected.rgba8, got.rgba8);
            }
        }
    };
    var workers = [_]Worker{ .{}, .{} };
    {
        const first = try std.Thread.spawn(.{}, Worker.run, .{ &workers[0], writer.buffered(), baseline });
        defer first.join();
        const second = try std.Thread.spawn(.{}, Worker.run, .{ &workers[1], writer.buffered(), baseline });
        second.join();
    }
    for (workers) |worker| try worker.result;
}

/// EXIF orientation parity: every desktop host hands out a JPEG's pixels
/// turned upright per its EXIF orientation (tag 274), the result ImageIO's
/// transformed thumbnail gives on Apple platforms and CSS
/// `image-orientation: from-image` gives in a WebView. The reported size
/// is the upright size, and a downscale fits the upright size. The stored
/// image has a distinct solid color per quadrant; the eight orientations
/// send its four corners to eight different arrangements, so the quadrant
/// colors pin each orientation, mirror images included.
pub fn checkExifOrientation(comptime decode: anytype) !void {
    const stored_width = 32;
    const stored_height = 48;
    // Stored quadrants, row-major: top-left, top-right, bottom-left, bottom-right.
    const colors = [4][3]u8{ .{ 220, 40, 40 }, .{ 40, 180, 60 }, .{ 40, 70, 220 }, .{ 240, 220, 70 } };
    var pixels: [stored_width * stored_height * 4]u8 = undefined;
    // 0 writes no EXIF segment at all.
    for (0..9) |orientation| {
        var jpeg_buffer: [4096]u8 = undefined;
        const jpeg = try quadrantJpeg(&jpeg_buffer, stored_width, stored_height, colors, @intCast(orientation));
        const transposed = orientation >= 5;
        // Full size, then pixel caps that force exact 3/4 and 1/2
        // downscales of the upright size. gdk-pixbuf's JPEG loader decodes
        // the halving itself and GdkPixbufLoader rescales to 3/4, so both
        // ways a downscaled pixbuf keeps its orientation are covered.
        for ([_]usize{ 4, 3, 2 }) |quarters| {
            const width = @as(usize, if (transposed) stored_height else stored_width) * quarters / 4;
            const height = @as(usize, if (transposed) stored_width else stored_height) * quarters / 4;
            const max_pixels = width * height;
            const decoded = decode(null, jpeg, &pixels, max_pixels) catch |err| {
                std.debug.print("EXIF orientation {d}, max_pixels {d}: {s}\n", .{ orientation, max_pixels, @errorName(err) });
                return err;
            };
            if (decoded.width != width or decoded.height != height) {
                std.debug.print("EXIF orientation {d}, max_pixels {d}: decoded {d}x{d}, expected {d}x{d}\n", .{ orientation, max_pixels, decoded.width, decoded.height, width, height });
                return error.TestExpectedEqual;
            }
            for (0..2) |qy| {
                for (0..2) |qx| {
                    const stored = storedQuadrant(orientation, qx, qy);
                    const expected = colors[stored[1] * 2 + stored[0]];
                    // The middle of the quadrant, clear of resampling at the seams.
                    const x = width / 4 + qx * width / 2;
                    const y = height / 4 + qy * height / 2;
                    const pixel = decoded.rgba8[(y * width + x) * 4 ..][0..4];
                    const matches = pixel[3] == 255 and for (0..3) |channel| {
                        // JPEG keeps the solid colors to within YCbCr rounding.
                        if (@abs(@as(i16, pixel[channel]) - @as(i16, expected[channel])) > 8) break false;
                    } else true;
                    if (!matches) {
                        std.debug.print("EXIF orientation {d}, max_pixels {d}: upright quadrant ({d},{d}) is {any}, expected stored quadrant ({d},{d}) {any}\n", .{ orientation, max_pixels, qx, qy, pixel.*, stored[0], stored[1], expected });
                        return error.TestExpectedEqual;
                    }
                }
            }
        }
    }
}

/// The stored quadrant (x, y) shown in upright quadrant (qx, qy), per the
/// EXIF orientation tag's definition: 2 mirrors left-right, 3 turns 180
/// degrees, 4 mirrors top-bottom, 5 transposes (mirrors across the
/// top-left/bottom-right diagonal), 6 needs a 90-degree clockwise turn,
/// 7 transverses (the other diagonal), 8 needs a 90-degree
/// counter-clockwise turn.
fn storedQuadrant(orientation: usize, qx: usize, qy: usize) [2]usize {
    return switch (orientation) {
        0, 1 => .{ qx, qy },
        2 => .{ 1 - qx, qy },
        3 => .{ 1 - qx, 1 - qy },
        4 => .{ qx, 1 - qy },
        5 => .{ qy, qx },
        6 => .{ qy, 1 - qx },
        7 => .{ 1 - qy, 1 - qx },
        8 => .{ 1 - qy, qx },
        else => unreachable,
    };
}

/// A baseline JPEG of solid 8x8 blocks colored by quadrant, with an EXIF
/// segment holding `orientation` (none for 0). Blocks carry only a DC
/// coefficient under an all-ones quantization table at 4:4:4 sampling, so
/// every decoder reproduces the colors to within YCbCr rounding, and both
/// sides being multiples of 16 puts the quadrant seams on block edges.
fn quadrantJpeg(buffer: []u8, width: u16, height: u16, colors: [4][3]u8, orientation: u16) ![]const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    try w.writeAll(&.{ 0xFF, 0xD8 }); // SOI
    if (orientation != 0) {
        // APP1 Exif: a big-endian TIFF header, then IFD0 with one SHORT
        // entry (tag 274) and no next IFD.
        try w.writeAll(&.{ 0xFF, 0xE1, 0x00, 34 });
        try w.writeAll("Exif\x00\x00" ++ "MM\x00\x2A\x00\x00\x00\x08" ++ "\x00\x01" ++ "\x01\x12\x00\x03\x00\x00\x00\x01");
        try w.writeInt(u16, orientation, .big);
        try w.writeAll(&.{ 0, 0, 0, 0, 0, 0 });
    }
    // DQT: table 0, all ones.
    try w.writeAll(&([_]u8{ 0xFF, 0xDB, 0x00, 67, 0x00 } ++ [_]u8{1} ** 64));
    // SOF0: 8-bit samples, Y/Cb/Cr at 1x1 sampling, all on table 0.
    try w.writeAll(&.{ 0xFF, 0xC0, 0x00, 17, 8 });
    try w.writeInt(u16, height, .big);
    try w.writeInt(u16, width, .big);
    try w.writeAll(&.{ 3, 1, 0x11, 0, 2, 0x11, 0, 3, 0x11, 0 });
    // DHT: DC table 0 is the standard luminance DC table (ITU-T T.81 K.3).
    // AC table 0 only needs end of block (0x00), the one AC symbol coded;
    // it lists 0x01 as well, so both get 2-bit codes. (Reusing the DC
    // table's symbols 0x00-0x0B here made ImageIO refuse the file: 0x0B
    // would be an 11-bit AC magnitude, which baseline JPEG does not have.)
    try w.writeAll(&.{ 0xFF, 0xC4, 0x00, 50, 0x00 });
    try w.writeAll(&dc_huffman.bits);
    for (0..dc_huffman.codes.len) |symbol| try w.writeByte(@intCast(symbol));
    try w.writeAll(&([_]u8{ 0x10, 0, 2 } ++ [_]u8{0} ** 14 ++ [_]u8{ 0x00, 0x01 }));
    // SOS: all three components on table 0, full spectrum.
    try w.writeAll(&.{ 0xFF, 0xDA, 0x00, 12, 3, 1, 0x00, 2, 0x00, 3, 0x00, 0, 63, 0 });
    var scan: ScanWriter = .{ .out = &w };
    var predictors = [3]i32{ 0, 0, 0 };
    const blocks_x = width / 8;
    const blocks_y = height / 8;
    for (0..blocks_y) |by| {
        for (0..blocks_x) |bx| {
            const quadrant = @as(usize, @intFromBool(by >= blocks_y / 2)) * 2 + @intFromBool(bx >= blocks_x / 2);
            for (yCbCr(colors[quadrant]), &predictors) |sample, *predictor| {
                // A block of constant sample s has DC = 8 * (s - 128) under
                // unit quantization, coded as the difference from the
                // previous block's DC of the same component.
                const dc = @as(i32, @intFromFloat(@round(sample * 8.0))) - 1024;
                try scan.putDc(dc - predictor.*);
                predictor.* = dc;
                try scan.put(0b00, 2); // AC end of block
            }
        }
    }
    try scan.flush();
    try w.writeAll(&.{ 0xFF, 0xD9 }); // EOI
    return w.buffered();
}

const dc_huffman: struct { bits: [16]u8, codes: [12]u16, lengths: [12]u5 } = blk: {
    const bits = [16]u8{ 0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0 };
    // Canonical codes, symbols 0-11 in order (T.81 Annex C).
    var codes: [12]u16 = undefined;
    var lengths: [12]u5 = undefined;
    var code: u16 = 0;
    var symbol: usize = 0;
    for (bits, 1..) |count, length| {
        for (0..count) |_| {
            codes[symbol] = code;
            lengths[symbol] = length;
            code += 1;
            symbol += 1;
        }
        code <<= 1;
    }
    break :blk .{ .bits = bits, .codes = codes, .lengths = lengths };
};

/// Entropy-coded scan bits, most significant first, with 0xFF stuffing.
const ScanWriter = struct {
    out: *std.Io.Writer,
    byte: u8 = 0,
    count: u4 = 0,

    fn put(self: *ScanWriter, code: u32, length: u5) !void {
        var remaining = length;
        while (remaining > 0) {
            remaining -= 1;
            self.byte = (self.byte << 1) | @as(u8, @intCast((code >> remaining) & 1));
            self.count += 1;
            if (self.count == 8) {
                try self.out.writeByte(self.byte);
                if (self.byte == 0xFF) try self.out.writeByte(0x00);
                self.byte = 0;
                self.count = 0;
            }
        }
    }

    /// A DC difference: its magnitude category's code, then the category's
    /// low bits of the difference (one's complement when negative).
    fn putDc(self: *ScanWriter, difference: i32) !void {
        const category: u5 = @intCast(32 - @clz(@abs(difference)));
        try self.put(dc_huffman.codes[category], dc_huffman.lengths[category]);
        if (category == 0) return;
        const raw: u32 = @bitCast(if (difference > 0) difference else difference - 1);
        try self.put(raw & ((@as(u32, 1) << category) - 1), category);
    }

    /// Pads the last byte with one bits.
    fn flush(self: *ScanWriter) !void {
        while (self.count != 0) try self.put(1, 1);
    }
};

/// JFIF's full-range BT.601 conversion.
fn yCbCr(rgb: [3]u8) [3]f64 {
    const r: f64 = @floatFromInt(rgb[0]);
    const g: f64 = @floatFromInt(rgb[1]);
    const b: f64 = @floatFromInt(rgb[2]);
    return .{
        0.299 * r + 0.587 * g + 0.114 * b,
        128.0 - 0.168736 * r - 0.331264 * g + 0.5 * b,
        128.0 + 0.5 * r - 0.418688 * g - 0.081312 * b,
    };
}
