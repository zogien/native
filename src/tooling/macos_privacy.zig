// Also embedded verbatim in the standalone build.zig emitted by native init.
pub const MacosPrivacy = struct {
    const lib = @import("std");

    display_name: []const u8 = "This app",
    web_camera: bool = true,
    web_microphone: bool = true,
    microphone: bool = false,
    system_audio: bool = false,

    /// Minimal shape shared by the SDK and standalone build graphs.
    pub const Security = struct {
        webviews: []const struct {
            permissions: struct {
                camera: ?[]const u8 = null,
                microphone: ?[]const u8 = null,
            } = .{},
        } = &.{},
    };

    pub fn webViewMayRequest(app: anytype, views: anytype, comptime permission: []const u8) bool {
        if (!lib.mem.eql(u8, @field(app, permission), "deny")) return true;
        for (views) |view| {
            if (@field(view.permissions, permission)) |answer| {
                if (!lib.mem.eql(u8, answer, "deny")) return true;
            }
        }
        return false;
    }

    pub fn write(self: MacosPrivacy, w: *lib.Io.Writer, dev: bool, custom_keys: []const []const u8) !void {
        const capture_name = if (dev) "This app" else self.display_name;
        if (self.web_camera) try usage(w, custom_keys, "NSCameraUsageDescription", self.display_name, " uses the camera when a page asks for it.");
        if (self.microphone) {
            try usage(w, custom_keys, "NSMicrophoneUsageDescription", capture_name, " captures microphone audio when you start recording.");
        } else if (self.web_microphone) {
            try usage(w, custom_keys, "NSMicrophoneUsageDescription", self.display_name, " uses the microphone when a page asks for it.");
        }
        if (self.system_audio) {
            try usage(w, custom_keys, "NSAudioCaptureUsageDescription", capture_name, " captures system audio when you start recording.");
            try usage(w, custom_keys, "NSScreenCaptureUsageDescription", capture_name, " captures system audio when you start recording.");
        }
    }

    fn usage(w: *lib.Io.Writer, custom_keys: []const []const u8, key: []const u8, name: []const u8, reason: []const u8) !void {
        for (custom_keys) |custom| if (lib.mem.eql(u8, custom, key)) return;
        try w.print("  <key>{s}</key>\n  <string>", .{key});
        try writeEscaped(w, name);
        try w.print("{s}</string>\n", .{reason});
    }

    pub fn writeEscaped(w: *lib.Io.Writer, text: []const u8) !void {
        for (text) |ch| switch (ch) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '"' => try w.writeAll("&quot;"),
            '\'' => try w.writeAll("&apos;"),
            0...8, 11...12, 14...0x1f => return error.InvalidName,
            else => try w.writeByte(ch),
        };
    }

    pub fn embed(self: MacosPrivacy, b: *lib.Build, mod: *lib.Build.Module, dock_visible: bool) void {
        var xml: lib.Io.Writer.Allocating = .init(b.allocator);
        if (!dock_visible) xml.writer.writeAll("  <key>LSUIElement</key>\n  <true/>\n") catch @panic("out of memory");
        self.write(&xml.writer, true, &.{}) catch @panic("could not encode the macOS usage description");
        if (xml.written().len == 0) return;
        const plist = b.fmt("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\"><dict>\n{s}</dict></plist>\n", .{xml.written()});
        // Emit bytes so a display name containing quotes, backslashes or UTF-8
        // cannot change the C source or add a trailing NUL to the section.
        var source: lib.Io.Writer.Allocating = .init(b.allocator);
        source.writer.writeAll("__attribute__((used,section(\"__TEXT,__info_plist\"))) static const unsigned char plist[] = {") catch @panic("out of memory");
        for (plist) |byte| source.writer.print("{d},", .{byte}) catch @panic("out of memory");
        source.writer.writeAll("};\n") catch @panic("out of memory");
        mod.addCSourceFile(.{ .file = b.addWriteFiles().add("native_sdk_macos_info_plist.c", source.written()), .flags = &.{} });
    }
};
