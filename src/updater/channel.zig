const std = @import("std");

const filename = "update-channel";

/// Return a manifest-owned slice so the selection survives the read buffer.
pub fn find(channels: []const []const u8, name: []const u8) ?[]const u8 {
    for (channels) |channel| if (std.mem.eql(u8, channel, name)) return channel;
    return null;
}

pub fn load(channels: []const []const u8, state_dir: ?[]const u8) []const u8 {
    if (channels.len == 0) return "stable";
    const path = state_dir orelse return channels[0];
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch return channels[0];
    defer dir.close(io);
    var buf: [33]u8 = undefined;
    const name = dir.readFile(io, filename, &buf) catch return channels[0];
    return find(channels, name) orelse channels[0];
}

pub fn save(path: []const u8, name: []const u8) !void {
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, path, .{});
    defer dir.close(io);
    var file = try dir.createFileAtomic(io, filename, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, name);
    try file.replace(io);
}
