//! Finder records for the root of a Native installer volume.
const std = @import("std");
const alias = @import("dmg_alias.zig");
const manifest = @import("manifest.zig");
const plist = @import("dmg_plist.zig");
const store = @import("ds_store.zig");

pub fn write(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, dmg: manifest.DmgMetadata, app: []const u8, background: []const u8) !void {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const picture = try alias.background(arena, root, background);
    const bytes = try encode(arena, dmg, app, picture, displayHeight());
    try root.writeFile(io, .{ .sub_path = ".DS_Store", .data = bytes });
}

// Finder serializes the complete window frame in bottom-up screen points.
// Ask CoreGraphics for the primary display when available. A worker without
// a display can still save the frame with a 100-point margin in Finder's
// native coordinates. Loading the framework here keeps cross-built CLIs
// independent of a macOS SDK on their build host.
fn displayHeight() ?u32 {
    if (@import("builtin").os.tag != .macos) return null;
    var cg = std.DynLib.open("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics") catch return null;
    defer cg.close();
    const Rect = extern struct { x: f64, y: f64, width: f64, height: f64 };
    const primary = cg.lookup(*const fn () callconv(.c) u32, "CGMainDisplayID") orelse return null;
    const bounds = cg.lookup(*const fn (u32) callconv(.c) Rect, "CGDisplayBounds") orelse return null;
    const id = primary();
    if (id == 0) return null;
    const h = bounds(id).height;
    return if (h > 0) @intFromFloat(h) else null;
}

fn encode(arena: std.mem.Allocator, dmg: manifest.DmgMetadata, app: []const u8, picture: []const u8, display_height: ?u32) ![]const u8 {
    const frame_height = @as(u32, dmg.window_height) + 36;
    const bottom = if (display_height) |h| h -| (100 + frame_height) else 100;
    const bounds = try std.fmt.allocPrint(arena, "{{{{100, {d}}}, {{{d}, {d}}}}}", .{ bottom, dmg.window_width, frame_height });
    const window = try plist.dictionary(arena, &.{
        .{ .key = "WindowBounds", .value = .{ .string = bounds } },
        .{ .key = "ViewStyle", .value = .{ .string = "icnv" } },
        .{ .key = "ShowToolbar", .value = .{ .boolean = false } },
        .{ .key = "ShowStatusBar", .value = .{ .boolean = false } },
        .{ .key = "ShowPathbar", .value = .{ .boolean = false } },
        .{ .key = "ShowSidebar", .value = .{ .boolean = false } },
        .{ .key = "ContainerShowSidebar", .value = .{ .boolean = false } },
        .{ .key = "ShowTabView", .value = .{ .boolean = false } },
        .{ .key = "PreviewPaneVisibility", .value = .{ .boolean = false } },
    });
    const view = try plist.dictionary(arena, &.{
        .{ .key = "viewOptionsVersion", .value = .{ .integer = 1 } },
        .{ .key = "backgroundType", .value = .{ .integer = 2 } },
        // Finder validates all three color components even for a picture background.
        .{ .key = "backgroundColorRed", .value = .{ .real = 1 } },
        .{ .key = "backgroundColorGreen", .value = .{ .real = 1 } },
        .{ .key = "backgroundColorBlue", .value = .{ .real = 1 } },
        .{ .key = "backgroundImageAlias", .value = .{ .data = picture } },
        .{ .key = "arrangeBy", .value = .{ .string = "none" } },
        .{ .key = "iconSize", .value = .{ .real = @floatFromInt(dmg.icon_size) } },
        .{ .key = "textSize", .value = .{ .real = 13 } },
        .{ .key = "labelOnBottom", .value = .{ .boolean = true } },
        .{ .key = "showItemInfo", .value = .{ .boolean = false } },
        .{ .key = "showIconPreview", .value = .{ .boolean = true } },
        .{ .key = "gridSpacing", .value = .{ .real = 100 } },
        .{ .key = "gridOffsetX", .value = .{ .real = 0 } },
        .{ .key = "gridOffsetY", .value = .{ .real = 0 } },
        .{ .key = "scrollPositionX", .value = .{ .real = 0 } },
        .{ .key = "scrollPositionY", .value = .{ .real = 0 } },
    });
    var records: std.ArrayList(store.Record) = .empty;
    try records.appendSlice(arena, &.{
        .{ .name = ".", .code = "bwsp", .kind = .blob, .data = window },
        .{ .name = ".", .code = "icvp", .kind = .blob, .data = view },
        .{ .name = ".", .code = "icvl", .kind = .type, .data = "icnv" },
        .{ .name = ".", .code = "vSrn", .kind = .long, .data = "\x00\x00\x00\x01" },
    });
    if (dmg.items.len == 0) {
        try addPosition(arena, &records, app, dmg.app_position);
        if (dmg.applications_link) try addPosition(arena, &records, "Applications", dmg.applications_position);
    } else for (dmg.items) |item| {
        const name = if (item.kind == .app) app else manifest.dmgItemDestinationName(item) orelse return error.InvalidDmgItem;
        try addPosition(arena, &records, name, item.position);
    }
    return store.encode(arena, records.items);
}

fn addPosition(arena: std.mem.Allocator, records: *std.ArrayList(store.Record), name: []const u8, position: manifest.DmgPosition) !void {
    const data = try arena.create([16]u8);
    var w = std.Io.Writer.fixed(data);
    for ([_]u32{ position.x, position.y, 0xffffffff, 0xffff0000 }) |v| try w.writeInt(u32, v, .big);
    try records.append(arena, .{ .name = name, .code = "Iloc", .kind = .blob, .data = data });
}

const check = @import("dmg_layout_test.zig").check;

test "DMG layout saves the default canvas and install positions" {
    try check(encode, .{}, "Demo.app", "generated TIFF alias", &.{ .{ "Demo.app", 166, 182 }, .{ "Applications", 486, 182 } });
}

test "DMG layout saves the custom canvas, picture and icon settings" {
    try check(encode, .{
        .window_width = 720,
        .window_height = 440,
        .icon_size = 144,
        .app_position = .{ .x = 180, .y = 210 },
        .applications_position = .{ .x = 540, .y = 210 },
    }, "Demo.app", "custom JPEG alias", &.{ .{ "Demo.app", 180, 210 }, .{ "Applications", 540, 210 } });
}

test "DMG layout omits the disabled Applications link" {
    try check(encode, .{ .applications_link = false }, "Demo.app", "picture", &.{.{ "Demo.app", 166, 182 }});
}

test "DMG layout saves explicit file and link names and positions" {
    try check(encode, .{ .items = &.{
        .{ .kind = .app, .position = .{ .x = 150, .y = 170 } },
        .{ .kind = .file, .path = "docs/read.pdf", .name = "Read \"Me\".pdf", .position = .{ .x = 260, .y = 330 } },
        .{ .kind = .link, .path = "/Library/QuickLook", .position = .{ .x = 400, .y = 330 } },
    } }, "Demo.app", "picture", &.{ .{ "Demo.app", 150, 170 }, .{ "Read \"Me\".pdf", 260, 330 }, .{ "QuickLook", 400, 330 } });
}

test "DMG layout preserves Chinese names and UTF-16 surrogate pairs" {
    try check(encode, .{}, "中文 🧭.app", "picture", &.{ .{ "中文 🧭.app", 166, 182 }, .{ "Applications", 486, 182 } });
}

test "DMG layout reads back a full manifest across multiple tree pages" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    var items: [64]manifest.DmgItemMetadata = undefined;
    var positions: [64]@import("dmg_layout_test.zig").Position = undefined;
    for (&items, &positions, 0..) |*item, *pos, i| {
        const name = if (i == 0) "Demo.app" else try std.fmt.allocPrint(scratch.allocator(), "file-{d}-" ++ "x" ** 240, .{i});
        const x: u16 = @intCast(i + 80);
        item.* = .{ .kind = if (i == 0) .app else .file, .name = name, .position = .{ .x = x, .y = 180 } };
        pos.* = .{ name, x, 180 };
    }
    try check(encode, .{ .items = &items }, "Demo.app", "picture", &positions);
}
