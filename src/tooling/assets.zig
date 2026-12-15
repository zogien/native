const std = @import("std");
const zig_assets = @import("assets");

pub const BundleStats = struct {
    asset_count: usize = 0,
    manifest_path: []const u8 = "asset-manifest.zon",
};

pub fn bundle(allocator: std.mem.Allocator, io: std.Io, assets_dir_path: []const u8, output_dir_path: []const u8) !BundleStats {
    var stderr = std.Io.File.stderr().writerStreaming(io, &.{});
    const diagnostics = &stderr.interface;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, output_dir_path) catch |err|
        return reportError(diagnostics, "create asset directory", output_dir_path, err);
    var assets_dir = cwd.openDir(io, assets_dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            try writeManifest(allocator, io, diagnostics, output_dir_path, &.{});
            return .{};
        },
        else => return reportError(diagnostics, "open asset directory", assets_dir_path, err),
    };
    defer assets_dir.close(io);

    var copied: std.ArrayList(zig_assets.Asset) = .empty;
    defer {
        for (copied.items) |asset| {
            allocator.free(asset.id);
            allocator.free(asset.source_path);
            allocator.free(asset.bundle_path);
        }
        copied.deinit(allocator);
    }

    var walker = try assets_dir.walk(allocator);
    defer walker.deinit();
    while (walker.next(io) catch |err| {
        return reportError(diagnostics, "walk asset directory", assets_dir_path, err);
    }) |entry| {
        if (entry.kind != .file) continue;
        const source_path = try std.fs.path.join(allocator, &.{ assets_dir_path, entry.path });
        defer allocator.free(source_path);
        const output_path = try std.fs.path.join(allocator, &.{ output_dir_path, entry.path });
        defer allocator.free(output_path);
        const result = try copyAsset(io, source_path, output_path, diagnostics);
        try copied.append(allocator, .{
            .id = try allocator.dupe(u8, entry.path),
            .kind = zig_assets.inferKind(entry.path),
            .source_path = try allocator.dupe(u8, source_path),
            .bundle_path = try allocator.dupe(u8, entry.path),
            .byte_len = result.byte_len,
            .hash = result.hash,
            .media_type = zig_assets.inferMediaType(entry.path),
        });
    }

    std.mem.sort(zig_assets.Asset, copied.items, {}, lessAsset);
    try writeManifest(allocator, io, diagnostics, output_dir_path, copied.items);
    return .{ .asset_count = copied.items.len };
}

// Reporting a failure must preserve the underlying I/O error, even if stderr fails.
fn reportError(diagnostics: *std.Io.Writer, action: []const u8, path: []const u8, err: anytype) @TypeOf(err) {
    diagnostics.print("error: could not {s} '{s}' ({t})\n", .{ action, path, err }) catch {};
    return err;
}

fn lessAsset(_: void, a: zig_assets.Asset, b: zig_assets.Asset) bool {
    return std.mem.lessThan(u8, a.id, b.id);
}

fn writeManifest(allocator: std.mem.Allocator, io: std.Io, diagnostics: *std.Io.Writer, output_dir_path: []const u8, assets: []const zig_assets.Asset) !void {
    const manifest_path = try std.fs.path.join(allocator, &.{ output_dir_path, "asset-manifest.zon" });
    defer allocator.free(manifest_path);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, ".{ .assets = .{\n");
    for (assets) |asset| {
        const hex = asset.hash.toHex();
        try out.appendSlice(allocator, "  .{ .id = \"");
        try out.appendSlice(allocator, asset.id);
        try out.appendSlice(allocator, "\", .bundle_path = \"");
        try out.appendSlice(allocator, asset.bundle_path);
        try out.appendSlice(allocator, "\", .source_path = \"");
        try out.appendSlice(allocator, asset.source_path);
        try out.appendSlice(allocator, "\", .byte_len = ");
        const byte_len_text = try std.fmt.allocPrint(allocator, "{d}", .{asset.byte_len});
        defer allocator.free(byte_len_text);
        try out.appendSlice(allocator, byte_len_text);
        try out.appendSlice(allocator, ", .hash = \"");
        try out.appendSlice(allocator, &hex);
        try out.appendSlice(allocator, "\"");
        if (asset.media_type) |media_type| {
            try out.appendSlice(allocator, ", .media_type = \"");
            try out.appendSlice(allocator, media_type);
            try out.appendSlice(allocator, "\"");
        }
        try out.appendSlice(allocator, " },\n");
    }
    try out.appendSlice(allocator, "} }\n");
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = manifest_path, .data = out.items }) catch |err|
        return reportError(diagnostics, "write asset manifest", manifest_path, err);
}

const CopyResult = struct {
    byte_len: u64,
    hash: zig_assets.Hash,
};

fn copyAsset(io: std.Io, source_path: []const u8, output_path: []const u8, diagnostics: *std.Io.Writer) !CopyResult {
    const cwd = std.Io.Dir.cwd();
    const source = cwd.openFile(io, source_path, .{}) catch |err|
        return reportError(diagnostics, "read asset", source_path, err);
    defer source.close(io);

    // A read error partway through the stream must not leave a truncated asset.
    var output = cwd.createFileAtomic(io, output_path, .{ .make_path = true, .replace = true }) catch |err|
        return reportError(diagnostics, "write asset", output_path, err);
    defer output.deinit(io);

    var buffer: [64 * 1024]u8 = undefined;
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var byte_len: u64 = 0;
    while (true) {
        const n = source.readStreaming(io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return reportError(diagnostics, "read asset", source_path, err),
        };
        const chunk = buffer[0..n];
        output.file.writeStreamingAll(io, chunk) catch |err|
            return reportError(diagnostics, "write asset", output_path, err);
        hasher.update(chunk);
        byte_len += n;
    }
    output.replace(io) catch |err|
        return reportError(diagnostics, "write asset", output_path, err);
    return .{ .byte_len = byte_len, .hash = .init(hasher.finalResult()) };
}

test "empty missing asset directory creates empty manifest" {
    const result = try bundle(std.testing.allocator, std.testing.io, "does-not-exist-assets", ".zig-cache/test-empty-assets");
    try std.testing.expectEqual(@as(usize, 0), result.asset_count);
}

test "bundle recursively copies frontend asset trees" {
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(std.testing.io, ".zig-cache/test-recursive-assets/src/assets") catch {};
    try cwd.writeFile(std.testing.io, .{ .sub_path = ".zig-cache/test-recursive-assets/src/index.html", .data = "<script src=\"/assets/app.js\"></script>" });
    try cwd.writeFile(std.testing.io, .{ .sub_path = ".zig-cache/test-recursive-assets/src/assets/app.js", .data = "console.log('native-sdk');" });

    const result = try bundle(std.testing.allocator, std.testing.io, ".zig-cache/test-recursive-assets/src", ".zig-cache/test-recursive-assets/out");

    try std.testing.expectEqual(@as(usize, 2), result.asset_count);
    var buffer: [64]u8 = undefined;
    var file = try cwd.openFile(std.testing.io, ".zig-cache/test-recursive-assets/out/assets/app.js", .{});
    defer file.close(std.testing.io);
    const len = try file.readPositionalAll(std.testing.io, &buffer, 0);
    try std.testing.expectEqualStrings("console.log('native-sdk');", buffer[0..len]);
}

test "bundle preserves sorted manifest and exact copies across the former 16 MiB limit" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const src = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/src", .{tmp.sub_path});
    defer allocator.free(src);
    const out = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/out", .{tmp.sub_path});
    defer allocator.free(out);
    try tmp.dir.createDirPath(io, "src/media/video");

    const limit = 16 * 1024 * 1024;
    const data = try allocator.alloc(u8, limit + 1);
    defer allocator.free(data);
    var prng = std.Random.DefaultPrng.init(42);
    prng.random().bytes(data);

    const sep = std.fs.path.sep_str;
    const files = [_]struct { path: []const u8, len: usize, media: ?[]const u8 }{
        .{ .path = "above.bin", .len = limit + 1, .media = "application/octet-stream" },
        .{ .path = "empty", .len = 0, .media = null },
        .{ .path = "media" ++ sep ++ "video" ++ sep ++ "at.mp4", .len = limit, .media = "video/mp4" },
        .{ .path = "z.dat", .len = limit - 1, .media = "application/octet-stream" },
    };
    // Write in reverse order. The manifest must be sorted by id on every filesystem.
    var src_dir = try tmp.dir.openDir(io, "src", .{});
    defer src_dir.close(io);
    for (0..files.len) |i| {
        const file = files[files.len - i - 1];
        try src_dir.writeFile(io, .{ .sub_path = file.path, .data = data[0..file.len] });
    }

    const result = try bundle(allocator, io, src, out);
    try std.testing.expectEqual(files.len, result.asset_count);
    var out_dir = try tmp.dir.openDir(io, "out", .{});
    defer out_dir.close(io);
    var expected_buf: [4096]u8 = undefined;
    var expected = std.Io.Writer.fixed(&expected_buf);
    try expected.writeAll(".{ .assets = .{\n");
    for (files) |file| {
        const bytes = data[0..file.len];
        const hash = zig_assets.hashHex(bytes);
        try expected.print("  .{{ .id = \"{s}\", .bundle_path = \"{s}\", .source_path = \"{s}{s}{s}\", .byte_len = {d}, .hash = \"{s}\"", .{
            file.path, file.path, src, sep, file.path, bytes.len, hash,
        });
        if (file.media) |media| try expected.print(", .media_type = \"{s}\"", .{media});
        try expected.writeAll(" },\n");

        const copy = try out_dir.openFile(io, file.path, .{});
        defer copy.close(io);
        try std.testing.expectEqual(bytes.len, try copy.length(io));
        var buffer: [8192]u8 = undefined;
        var offset: usize = 0;
        while (offset < bytes.len) {
            const n = try copy.readPositionalAll(io, &buffer, offset);
            try std.testing.expect(n > 0);
            try std.testing.expectEqualSlices(u8, bytes[offset..][0..n], buffer[0..n]);
            offset += n;
        }
    }
    try expected.writeAll("} }\n");
    var manifest: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(expected.buffered(), try out_dir.readFile(io, result.manifest_path, &manifest));
}

test "copyAsset identifies the failing path and returns the original error" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const src = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/source.mp4", .{tmp.sub_path});
    defer allocator.free(src);
    const dest = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/destination.mp4", .{tmp.sub_path});
    defer allocator.free(dest);

    var buffer: [512]u8 = undefined;
    var diagnostics = std.Io.Writer.fixed(&buffer);
    try std.testing.expectError(error.FileNotFound, copyAsset(io, src, dest, &diagnostics));
    try std.testing.expect(std.mem.indexOf(u8, diagnostics.buffered(), src) != null);
    try std.testing.expect(std.mem.indexOf(u8, diagnostics.buffered(), "FileNotFound") != null);

    // A directory cannot be replaced by a file. The error name varies by platform.
    try tmp.dir.writeFile(io, .{ .sub_path = "source.mp4", .data = "data" });
    try tmp.dir.createDirPath(io, "destination.mp4");
    diagnostics = .fixed(&buffer);
    if (copyAsset(io, src, dest, &diagnostics)) |_| {
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expect(std.mem.indexOf(u8, diagnostics.buffered(), dest) != null);
        try std.testing.expect(std.mem.indexOf(u8, diagnostics.buffered(), @errorName(err)) != null);
    }
}
