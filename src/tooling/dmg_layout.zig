//! Finder records for the root of a Native installer volume.
const std = @import("std");
const alias = @import("dmg_alias.zig");
const manifest = @import("manifest.zig");
const plist = @import("dmg_plist.zig");
const store = @import("ds_store.zig");

pub fn write(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, dmg: manifest.DmgMetadata, volume: []const u8, app: []const u8, background: []const u8) !void {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const picture = try alias.background(arena, root, volume, background);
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
