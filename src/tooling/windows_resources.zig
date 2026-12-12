//! The resources a Windows app executable carries: the app icon and the
//! version information. Explorer, the taskbar, file properties and Task
//! Manager read both from the .exe itself, and the Windows host falls
//! back to the embedded icon for every window and the tray when the app's
//! icon_path cannot be loaded (a packaged frontend app ships no
//! assets\icon.png). Electron (rcedit at package time) and Tauri
//! (tauri-build at compile time) both write the same two resources.
//!
//! The tool writes `app.rc` and the `app.ico` it names into an output
//! directory; the build graph compiles the script into the executable
//! with addWin32ResourceFile. Both build paths run it: build/app.zig for
//! apps built through addApp (TypeScript, canvas and zig-core apps), and
//! the build.zig `native init --frontend` writes, which builds a frontend
//! app's executable itself.
//!
//!   windows-resources <out-dir> <icon> <fallback-ico> <exe-name> <product-name> <version> [<company-name>]
//!
//! <company-name> is the manifest's `publisher`, the CompanyName the
//! file's properties show (Electron takes it from package.json's author,
//! Tauri from bundle.publisher). The build graph leaves it out when the
//! manifest names no publisher, and the script then carries none.
//!
//! <icon> is a prebuilt .ico, copied untouched, or a square PNG/SVG
//! source rendered through the app-icon pipeline `native package` uses for
//! the artifact's app-icon.ico. The build graph passes the SDK's default
//! icon when the manifest names no usable icon, as macOS packaging does.
//! An icon that cannot be used (not square, an unsupported SVG, a broken
//! .ico) prints a warning and embeds <fallback-ico>, the SDK's default:
//! the dev build keeps running, and `native package` and `native
//! validate` stay the places that reject the icon.

const std = @import("std");
const app_icon = @import("app_icon");

/// The icon's resource id. Electron and the Windows SDK templates use 1
/// (IDR_MAINFRAME); Explorer shows the first icon group, and the Windows
/// host loads this id when icon_path cannot be loaded.
pub const icon_resource_id = 1;

pub const VersionNumbers = [4]u16;

/// The numeric FILEVERSION/PRODUCTVERSION fields from a manifest version
/// string: its leading major.minor.patch, with the fourth field 0. A
/// pre-release or build suffix ("0.11.1-fork.9") stays in the string
/// fields only. A version without three numeric fields that fit 16 bits
/// gives 0.0.0.0, while the string fields keep the version as written.
pub fn versionNumbers(version: []const u8) VersionNumbers {
    var numbers: VersionNumbers = .{ 0, 0, 0, 0 };
    var rest = version;
    for (0..3) |index| {
        var end: usize = 0;
        while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
        if (end == 0) return .{ 0, 0, 0, 0 };
        numbers[index] = std.fmt.parseInt(u16, rest[0..end], 10) catch return .{ 0, 0, 0, 0 };
        rest = rest[end..];
        if (index < 2) {
            if (rest.len == 0 or rest[0] != '.') return .{ 0, 0, 0, 0 };
            rest = rest[1..];
        }
    }
    return numbers;
}

/// A resource-script string literal body: `"` doubles and `\` escapes, as
/// rc.exe reads them. Control characters (a manifest name has none, but a
/// stray tab or newline must not split the literal) become spaces.
fn appendRcString(out: *std.ArrayList(u8), gpa: std.mem.Allocator, text: []const u8) !void {
    for (text) |byte| {
        switch (byte) {
            '"' => try out.appendSlice(gpa, "\"\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            0...0x1f, 0x7f => try out.append(gpa, ' '),
            else => try out.append(gpa, byte),
        }
    }
}

pub const Script = struct {
    exe_name: []const u8,
    product_name: []const u8,
    version: []const u8,
    /// CompanyName, or null to write none.
    company_name: ?[]const u8 = null,
};

/// The icon file the script names, written beside it. The resource
/// compiler searches the script's own directory first, so a bare name
/// resolves there from any working directory. (An absolute path does not
/// work: Zig 0.16's resource compiler opens it and then keeps searching
/// its include directories with the absolute path, which fails on
/// Windows with BadPathName.)
pub const icon_file_name = "app.ico";
pub const script_file_name = "app.rc";

/// The resource script. UTF-8 throughout (`code_page(65001)`), so a
/// non-ASCII display name reaches the version block as the same text; the
/// values are wide literals, which VERSIONINFO stores as UTF-16 anyway.
/// The string table is US English / Unicode (040904b0), the block every
/// Windows tool reads first, as Electron and Tauri write it.
pub fn renderScript(gpa: std.mem.Allocator, script: Script) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const numbers = versionNumbers(script.version);
    var numbers_text: [32]u8 = undefined;
    const numbers_rc = try std.fmt.bufPrint(&numbers_text, "{d},{d},{d},{d}", .{ numbers[0], numbers[1], numbers[2], numbers[3] });

    try out.appendSlice(gpa, "#pragma code_page(65001)\n\n");
    try out.print(gpa, "{d} ICON \"{s}\"\n\n", .{ icon_resource_id, icon_file_name });

    try out.print(gpa,
        \\1 VERSIONINFO
        \\FILEVERSION {s}
        \\PRODUCTVERSION {s}
        \\FILEFLAGSMASK 0x3F
        \\FILEFLAGS 0x0
        \\FILEOS 0x40004
        \\FILETYPE 0x1
        \\FILESUBTYPE 0x0
        \\BEGIN
        \\    BLOCK "StringFileInfo"
        \\    BEGIN
        \\        BLOCK "040904b0"
        \\        BEGIN
        \\
    , .{ numbers_rc, numbers_rc });
    const values = [_]struct { key: []const u8, value: ?[]const u8, exe_suffix: bool = false }{
        .{ .key = "CompanyName", .value = script.company_name },
        .{ .key = "FileDescription", .value = script.product_name },
        .{ .key = "FileVersion", .value = script.version },
        .{ .key = "InternalName", .value = script.exe_name },
        .{ .key = "OriginalFilename", .value = script.exe_name, .exe_suffix = true },
        .{ .key = "ProductName", .value = script.product_name },
        .{ .key = "ProductVersion", .value = script.version },
    };
    for (values) |entry| {
        const value = entry.value orelse continue;
        try out.print(gpa, "            VALUE \"{s}\", L\"", .{entry.key});
        try appendRcString(&out, gpa, value);
        if (entry.exe_suffix) try out.appendSlice(gpa, ".exe");
        try out.appendSlice(gpa, "\"\n");
    }
    try out.appendSlice(gpa,
        \\        END
        \\    END
        \\    BLOCK "VarFileInfo"
        \\    BEGIN
        \\        VALUE "Translation", 0x409, 1200
        \\    END
        \\END
        \\
    );
    return out.toOwnedSlice(gpa);
}

/// Whether `bytes` is an .ico the resource compiler accepts: the icon
/// directory header, at least one image, and every image inside the file.
pub fn icoIsValid(bytes: []const u8) bool {
    var iterator = app_icon.IcoIterator.init(bytes) orelse return false;
    if (iterator.count == 0) return false;
    while (iterator.index < iterator.count) {
        const entry = iterator.next() orelse return false;
        if (entry.data.len == 0) return false;
    }
    return true;
}

const IconBytes = union(enum) {
    ico: []u8,
    /// Why the source cannot be used, in the words `native package` prints.
    invalid: []const u8,
};

/// The .ico bytes for `icon_path`: a prebuilt .ico untouched, or the
/// app-icon pipeline's render of a PNG/SVG source. A source that cannot
/// be used gives the reason instead, written into `message_buffer`.
fn iconBytes(gpa: std.mem.Allocator, io: std.Io, icon_path: []const u8, message_buffer: []u8) !IconBytes {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, icon_path, gpa, .limited(64 * 1024 * 1024));
    if (app_icon.pathHasExtension(icon_path, ".ico")) {
        if (icoIsValid(bytes)) return .{ .ico = bytes };
        gpa.free(bytes);
        return .{ .invalid = std.fmt.bufPrint(message_buffer, "icon {s} is not a valid .ico file (no icon directory, or an image outside the file)", .{icon_path}) catch "the icon is not a valid .ico file" };
    }
    defer gpa.free(bytes);
    const kind = app_icon.sourceKindForPath(icon_path) orelse
        return .{ .invalid = app_icon.formatBadExtensionMessage(message_buffer, icon_path) };
    switch (try app_icon.loadSource(gpa, bytes, kind)) {
        .ok => |loaded| {
            var source = loaded;
            defer source.deinit(gpa);
            return .{ .ico = try app_icon.buildIco(gpa, &source) };
        },
        .issue => |issue| return .{ .invalid = switch (issue) {
            .not_square => |dims| app_icon.formatNotSquareMessage(message_buffer, icon_path, dims.width, dims.height),
            .unsupported => app_icon.formatUnsupportedMessage(message_buffer, icon_path),
        } },
    }
}

fn usage() noreturn {
    std.debug.print("usage: windows-resources <out-dir> <icon> <fallback-ico> <exe-name> <product-name> <version> [<company-name>]\n", .{});
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 7 and args.len != 8) usage();
    const out_path = args[1];

    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, out_path);
    var out_dir = try cwd.openDir(io, out_path, .{});
    defer out_dir.close(io);

    var message_buffer: [512]u8 = undefined;
    const ico = switch (try iconBytes(gpa, io, args[2], &message_buffer)) {
        .ico => |bytes| bytes,
        .invalid => |message| fallback: {
            std.debug.print("warning: {s}\nwarning: the Windows executable embeds the SDK's default icon until the app icon is fixed\n", .{message});
            switch (try iconBytes(gpa, io, args[3], &message_buffer)) {
                .ico => |bytes| break :fallback bytes,
                .invalid => |fallback_message| {
                    std.debug.print("error: {s}\n", .{fallback_message});
                    std.process.exit(1);
                },
            }
        },
    };
    defer gpa.free(ico);
    try out_dir.writeFile(io, .{ .sub_path = icon_file_name, .data = ico });

    const script = try renderScript(gpa, .{
        .exe_name = args[4],
        .product_name = args[5],
        .version = args[6],
        .company_name = if (args.len == 8) args[7] else null,
    });
    defer gpa.free(script);
    try out_dir.writeFile(io, .{ .sub_path = script_file_name, .data = script });
}

test "version numbers take the leading major.minor.patch" {
    try std.testing.expectEqual(VersionNumbers{ 1, 2, 3, 0 }, versionNumbers("1.2.3"));
    try std.testing.expectEqual(VersionNumbers{ 0, 11, 1, 0 }, versionNumbers("0.11.1-fork.9"));
    try std.testing.expectEqual(VersionNumbers{ 2, 0, 10, 0 }, versionNumbers("2.0.10+build.7"));
    try std.testing.expectEqual(VersionNumbers{ 0, 0, 0, 0 }, versionNumbers("1.2"));
    try std.testing.expectEqual(VersionNumbers{ 0, 0, 0, 0 }, versionNumbers("v1.2.3"));
    try std.testing.expectEqual(VersionNumbers{ 0, 0, 0, 0 }, versionNumbers("70000.0.0"));
    try std.testing.expectEqual(VersionNumbers{ 0, 0, 0, 0 }, versionNumbers(""));
}

test "the script names the icon and writes every version string" {
    const gpa = std.testing.allocator;
    const script = try renderScript(gpa, .{
        .exe_name = "notes",
        .product_name = "Notes",
        .version = "1.4.0-beta.2",
    });
    defer gpa.free(script);
    try std.testing.expect(std.mem.startsWith(u8, script, "#pragma code_page(65001)\n"));
    try std.testing.expect(std.mem.indexOf(u8, script, "1 ICON \"app.ico\"\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "FILEVERSION 1,4,0,0\nPRODUCTVERSION 1,4,0,0\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "VALUE \"FileDescription\", L\"Notes\"\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "VALUE \"FileVersion\", L\"1.4.0-beta.2\"\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "VALUE \"InternalName\", L\"notes\"\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "VALUE \"OriginalFilename\", L\"notes.exe\"\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "VALUE \"ProductName\", L\"Notes\"\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "VALUE \"Translation\", 0x409, 1200\n") != null);
    // No publisher, no CompanyName.
    try std.testing.expect(std.mem.indexOf(u8, script, "CompanyName") == null);
}

test "the publisher is the CompanyName, non-ASCII text and quotes intact" {
    const gpa = std.testing.allocator;
    const script = try renderScript(gpa, .{
        .exe_name = "notes",
        .product_name = "Notes",
        .version = "1.0.0",
        .company_name = "示例软件 \"Beta\" \\ Co.",
    });
    defer gpa.free(script);
    try std.testing.expect(std.mem.indexOf(u8, script, "VALUE \"CompanyName\", L\"示例软件 \"\"Beta\"\" \\\\ Co.\"\n") != null);
    // Inside the US English string table, before the other names.
    const table = std.mem.indexOf(u8, script, "BLOCK \"040904b0\"").?;
    const company = std.mem.indexOf(u8, script, "CompanyName").?;
    try std.testing.expect(table < company and company < std.mem.indexOf(u8, script, "FileDescription").?);
}

test "names keep non-ASCII text and escape the literal's own syntax" {
    const gpa = std.testing.allocator;
    const script = try renderScript(gpa, .{
        .exe_name = "app",
        .product_name = "笔记 \"Pro\"\\\tbeta",
        .version = "1.0.0",
    });
    defer gpa.free(script);
    try std.testing.expect(std.mem.indexOf(u8, script, "VALUE \"ProductName\", L\"笔记 \"\"Pro\"\"\\\\ beta\"\n") != null);
}

test "an .ico is valid with a directory whose images lie inside the file" {
    const gpa = std.testing.allocator;
    const png = [_]u8{ 0x89, 'P', 'N', 'G' };
    const ico = try app_icon.writeIco(gpa, &.{ .{ .size = 16, .data = &png }, .{ .size = 256, .data = &png } });
    defer gpa.free(ico);
    try std.testing.expect(icoIsValid(ico));
    // Truncated inside the last image, an empty directory, a wrong type
    // field, and bytes that are not an icon at all.
    try std.testing.expect(!icoIsValid(ico[0 .. ico.len - 1]));
    try std.testing.expect(!icoIsValid(&.{ 0, 0, 1, 0, 0, 0 }));
    try std.testing.expect(!icoIsValid(&.{ 0, 0, 2, 0, 0, 0 }));
    try std.testing.expect(!icoIsValid("not an icon"));
}
