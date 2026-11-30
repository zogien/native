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
