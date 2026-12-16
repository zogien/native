//! The launcher and helper of an installed Native SDK app, and the
//! uninstaller of installations the SDK's earlier setup program made: one
//! small program in several roles. The installer itself is an NSIS
//! program (src/tooling/windows_nsis.zig) that copies this one to the
//! stable `<root>\<name>.exe`.
//!
//!   <root>\<name>.exe    the launcher at a stable path: finishes a staged
//!                        version switch while the app is not running, then
//!                        starts app\bin\<executable> with the same
//!                        arguments. The Start menu shortcut, file
//!                        associations and URL schemes point here. An
//!                        installation for all users never switches here:
//!                        its root is not writable by the user.
//!   <name>.exe --installer-helper <verb> ...
//!                        what the NSIS installer and uninstaller cannot do
//!                        with NSIS's own plugins (see `Helper`). Shows
//!                        nothing and answers with its exit code.
//!   <name>.exe --uninstall [--silent]
//!                        removes an installation the earlier setup program
//!                        made: the shortcut, the registry entries and the
//!                        install folder. User data under the app's data
//!                        directories stays. The NSIS installer's own
//!                        installations uninstall with `uninstall.exe`.
//!   <name>.exe --apply-elevated <app pid> <staging dir>
//!                        started with administrator approval when an app
//!                        installed for all users restarts into a release
//!                        it staged per user: installs it once the app has
//!                        exited (elevated_apply.zig). It never starts the
//!                        app; the user's own launcher does, as the user.

const std = @import("std");
const builtin = @import("builtin");
const feed = @import("update_feed");
const install_config = @import("config.zig");
const elevated_apply = @import("elevated_apply.zig");
const machine = @import("machine.zig");
const install_switch = @import("switch.zig");
const win = @import("win32.zig");

const InstallConfig = install_config.InstallConfig;
const Scope = install_config.Scope;

pub const launcher_file_in_image = "native-launcher.exe";

const exit_ok: u8 = 0;
const exit_failed: u8 = 1;
const exit_app_running: u8 = 2;
const exit_cancelled: u8 = 3;

const Context = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    silent: bool,
    title: []const u8,
};

pub fn main(init: std.process.Init) u8 {
    if (comptime builtin.os.tag != .windows) @compileError("the Native SDK launcher targets Windows");
    var arena_state = std.heap.ArenaAllocator.init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var argv: std.ArrayList([]const u8) = .empty;
    var iterator = std.process.Args.Iterator.initAllocator(init.minimal.args, arena) catch return exit_failed;
    while (iterator.next()) |argument| argv.append(arena, arena.dupe(u8, argument) catch return exit_failed) catch return exit_failed;
    const args = if (argv.items.len > 0) argv.items[1..] else argv.items;

    var context: Context = .{ .gpa = arena, .io = init.io, .silent = hasFlag(args, "--silent"), .title = "Setup" };
    if (args.len >= 1 and std.mem.eql(u8, args[0], "--installer-helper")) {
        context.silent = true;
        const helper = parseHelper(args[1..]) orelse return helper_usage;
        return runHelper(&context, helper);
    }
    const own_path = ownPath(arena) catch return exit_failed;

    if (args.len >= 1 and std.mem.eql(u8, args[0], "--apply-after")) {
        return applyAfter(&context, own_path, args[1..]) catch |err| fail(&context, "The update could not be installed ({s}).", .{@errorName(err)});
    }
    if (args.len >= 1 and std.mem.eql(u8, args[0], "--apply-elevated")) {
        return applyElevated(&context, own_path, args[1..]) catch |err| fail(&context, "The update could not be installed ({s}).", .{@errorName(err)});
    }
    if (args.len >= 1 and std.mem.eql(u8, args[0], "--uninstall-finish")) {
        return uninstallFinish(&context, args[1..]) catch |err| fail(&context, "The app could not be removed completely ({s}).", .{@errorName(err)});
    }
    if (args.len >= 1 and std.mem.eql(u8, args[0], "--uninstall")) {
        return uninstall(&context, own_path) catch |err| fail(&context, "The app could not be uninstalled ({s}).", .{@errorName(err)});
    }
    return launch(&context, own_path) catch |err| fail(&context, "The app could not be started ({s}).", .{@errorName(err)});
}

// ---------------------------------------------------------------------------
// Launcher

fn launch(context: *Context, own_path: []const u8) !u8 {
    const root_path = std.fs.path.dirname(own_path) orelse return error.InvalidInstallRoot;
    var root = try std.Io.Dir.cwd().openDir(context.io, root_path, .{});
    defer root.close(context.io);

    applyPending(context, root, root_path);
    return startApp(context, root, root_path, commandLineTail(std.mem.span(win.GetCommandLineW())));
}

/// The app asked to restart into a staged version: wait for it to exit,
/// switch, and start the new version. With `--after-elevated <pid>` (an
/// installation for all users), that elevated launcher installs the
/// release; this one waits for it, up to ten minutes, and then starts the
/// app as the user.
fn applyAfter(context: *Context, own_path: []const u8, args: []const []const u8) !u8 {
    if (args.len < 1) return error.InvalidArguments;
    const pid = std.fmt.parseInt(win.DWORD, args[0], 10) catch return error.InvalidArguments;
    const elevated_pid: ?win.DWORD = if (args.len >= 3 and std.mem.eql(u8, args[1], "--after-elevated"))
        std.fmt.parseInt(win.DWORD, args[2], 10) catch return error.InvalidArguments
    else
        null;
    // Opened before anything else, while the elevated launcher still
    // waits for the app, so its process id cannot have been reused.
    const elevated: ?win.HANDLE = if (elevated_pid) |id| win.OpenProcess(win.SYNCHRONIZE, 0, id) else null;
    defer if (elevated) |handle| {
        _ = win.CloseHandle(handle);
    };
    if (win.OpenProcess(win.SYNCHRONIZE, 0, pid)) |handle| {
        const exited = win.WaitForSingleObject(handle, 60_000) == win.WAIT_OBJECT_0;
        _ = win.CloseHandle(handle);
        // An app that did not quit keeps running, and its staged release
        // waits for the next launch.
        if (!exited) return exit_ok;
    }
    if (elevated_pid) |id| _ = waitForExit(elevated, id, 10 * 60 * 1000);
    const root_path = std.fs.path.dirname(own_path) orelse return error.InvalidInstallRoot;
    var root = try std.Io.Dir.cwd().openDir(context.io, root_path, .{});
    defer root.close(context.io);
    // Helper processes the app started (its services host) exit with it.
    var waited: usize = 0;
    while (waited < 40 and try appRunning(context, root_path)) : (waited += 1) win.Sleep(250);
    applyPending(context, root, root_path);
    return startApp(context, root, root_path, &.{});
}

/// Moves a staged version into place while nothing runs from app\
/// (Windows would rename the directory under a running app), and records
/// the switch for the new version's updater to report.
fn applyPending(context: *Context, root: std.Io.Dir, root_path: []const u8) void {
    const installed = readInstalledConfig(context, root) catch null;
    // The user cannot write an installation for all users; its releases
    // switch in the elevated launcher.
    if (installed) |config| if (machine.isMachineInstall(config.bundle_id, root_path)) return;
    // Launchers starting together (a restart and a click on the shortcut)
    // take turns, so only one of them switches.
    const lock = if (installed) |config| switchLock(context.gpa, config.bundle_id) else null;
    defer if (lock) |handle| {
        _ = win.ReleaseMutex(handle);
        _ = win.CloseHandle(handle);
    };
    if (appRunning(context, root_path) catch true) return;
    const before = if (installed) |config| config.version else "";
    const outcome = install_switch.applyStaged(root, context.io) catch return;
    if (outcome != .switched) return;
    const after = (readInstalledConfig(context, root) catch return).version;
    const record = std.fmt.allocPrint(context.gpa, "updated {s} {s}\n", .{ before, after }) catch return;
    root.writeFile(context.io, .{ .sub_path = install_switch.update_result, .data = record }) catch {};
}

/// The per-app mutex a version switch holds, owned once this returns; null
/// when it cannot be created or waited for, and the switch goes ahead.
fn switchLock(allocator: std.mem.Allocator, bundle_id: []const u8) ?win.HANDLE {
    const name = std.fmt.allocPrint(allocator, "Local\\native-sdk-switch-{s}", .{bundle_id}) catch return null;
    const name_w = wide(allocator, name) catch return null;
    const handle = win.CreateMutexW(null, 0, name_w) orelse return null;
    const waited = win.WaitForSingleObject(handle, 30_000);
    if (waited == win.WAIT_OBJECT_0 or waited == win.WAIT_ABANDONED) return handle;
    _ = win.CloseHandle(handle);
    return null;
}

fn startApp(context: *Context, root: std.Io.Dir, root_path: []const u8, arguments: []const u16) !u8 {
    const config = try readInstalledConfig(context, root);
    context.title = config.display_name;
    const executable = try std.fs.path.join(context.gpa, &.{ root_path, install_switch.current, "bin", config.executable });
    const process = try startProcess(context.gpa, executable, arguments);
    _ = win.AllowSetForegroundWindow(process.dwProcessId);
    _ = win.CloseHandle(process.hThread);
    _ = win.CloseHandle(process.hProcess);
    return exit_ok;
}

/// `--apply-elevated <app pid> <staging dir>`: installs a release an app
/// installed for all users staged per user, with the administrator
/// approval this process was started with. Refuses to run unelevated or
/// from any root but the installation for all users the registry records.
fn applyElevated(context: *Context, own_path: []const u8, args: []const []const u8) !u8 {
    if (args.len < 2) return error.InvalidArguments;
    const pid = std.fmt.parseInt(win.DWORD, args[0], 10) catch return error.InvalidArguments;
    const staging_path = args[1];
    if (!std.fs.path.isAbsolute(staging_path)) return error.InvalidArguments;
    if (!win.isElevated()) return error.NotElevated;
    const root_path = std.fs.path.dirname(own_path) orelse return error.InvalidInstallRoot;
    var root = try std.Io.Dir.cwd().openDir(context.io, root_path, .{});
    defer root.close(context.io);
    const installed = try readInstalledConfig(context, root);
    context.title = installed.display_name;
    if (!machine.isMachineInstall(installed.bundle_id, root_path)) return error.NotInstalledForAllUsers;
    const target = comptime feed.currentTarget() orelse @compileError("the launcher targets a Windows architecture the updater supports");

    const app = win.OpenProcess(win.SYNCHRONIZE, 0, pid);
    defer if (app) |handle| {
        _ = win.CloseHandle(handle);
    };
    // An app that did not quit keeps running; its release stays staged.
    if (!waitForExit(app, pid, 60_000)) return exit_app_running;
    var waited: usize = 0;
    while (waited < 40 and try appRunning(context, root_path)) : (waited += 1) win.Sleep(250);
    // Someone (another user, too) still runs the app from app\.
    if (try appRunning(context, root_path)) return exit_app_running;

    const lock = switchLock(context.gpa, installed.bundle_id);
    defer if (lock) |handle| {
        _ = win.ReleaseMutex(handle);
        _ = win.CloseHandle(handle);
    };
    var staging = try std.Io.Dir.cwd().openDir(context.io, staging_path, .{});
    defer staging.close(context.io);
    try elevated_apply.apply(context.gpa, context.io, root, staging, target);
    refreshRunningLauncher(context, root, root_path, installed.name);
    return exit_ok;
}

/// Waits up to `timeout_ms` for process `pid`, opened as `handle`, to
/// exit; true once it has. A process this one may not open (an elevated
/// one, or another account's when an administrator approved with their
/// own credentials) is watched in the process list instead, which needs
/// no access to it.
fn waitForExit(handle: ?win.HANDLE, pid: win.DWORD, timeout_ms: u32) bool {
    if (handle) |opened| return win.WaitForSingleObject(opened, timeout_ms) == win.WAIT_OBJECT_0;
    var waited: u32 = 0;
    while (processListed(pid)) : (waited += 250) {
        if (waited >= timeout_ms) return false;
        win.Sleep(250);
    }
    return true;
}

fn processListed(pid: win.DWORD) bool {
    var pids: [4096]win.DWORD = undefined;
    var needed: win.DWORD = 0;
    if (win.K32EnumProcesses(&pids, @sizeOf(@TypeOf(pids)), &needed) == 0) return false;
    return std.mem.indexOfScalar(win.DWORD, pids[0 .. needed / @sizeOf(win.DWORD)], pid) != null;
}

/// A release can ship a newer launcher than the installed one. The
/// installed one is running (this process, and the user's launcher
/// waiting to restart the app), and Windows renames a running executable
/// but does not delete it: it moves aside to `<name>.exe.old`, which goes
/// now, or at the next restart of Windows.
fn refreshRunningLauncher(context: *Context, root: std.Io.Dir, root_path: []const u8, name: []const u8) void {
    const launcher_name = std.fmt.allocPrint(context.gpa, "{s}.exe", .{name}) catch return;
    const limit: std.Io.Limit = .limited(16 * 1024 * 1024);
    const bundled = root.readFileAlloc(context.io, install_switch.current ++ "/" ++ launcher_file_in_image, context.gpa, limit) catch return;
    const installed = root.readFileAlloc(context.io, launcher_name, context.gpa, limit) catch return;
    if (std.mem.eql(u8, bundled, installed)) return;
    const launcher = launcherPath(context.gpa, root_path, name) catch return;
    const launcher_w = wide(context.gpa, launcher) catch return;
    const old_w = wide(context.gpa, std.fmt.allocPrint(context.gpa, "{s}.old", .{launcher}) catch return) catch return;
    const bundled_w = wide(context.gpa, std.fs.path.join(context.gpa, &.{ root_path, install_switch.current, launcher_file_in_image }) catch return) catch return;
    _ = win.DeleteFileW(old_w);
    if (win.MoveFileExW(launcher_w, old_w, win.MOVEFILE_REPLACE_EXISTING) == 0) return;
    if (win.CopyFileW(bundled_w, launcher_w, 0) == 0) {
        _ = win.MoveFileExW(old_w, launcher_w, win.MOVEFILE_REPLACE_EXISTING);
        return;
    }
    if (win.DeleteFileW(old_w) == 0) _ = win.MoveFileExW(old_w, null, win.MOVEFILE_DELAY_UNTIL_REBOOT);
}

// ---------------------------------------------------------------------------
// Installer helper

/// What the NSIS installer and uninstaller ask of this program with
/// `--installer-helper <verb> <arguments>`: the steps NSIS's own plugins
/// cannot take. Every path is absolute. A helper shows nothing; it
/// answers with its exit code, and 3 for arguments it does not accept.
pub const Helper = union(enum) {
    /// `running <root>`: exits 1 while any process runs from <root>\app\,
    /// 0 otherwise.
    running: []const u8,
    /// `owner <root> <bundle id> <image manifest>`: exits 0 for this
    /// app or a free folder, 1 for another app or an unknown image.
    owner: struct { root: []const u8, bundle_id: []const u8, manifest: []const u8 },
    /// `shortcut <root> <link>`: writes the shortcut <link> to the
    /// installed launcher, carrying the app's bundle id as its
    /// AppUserModelID like the app's windows; 1 when it fails.
    shortcut: struct { root: []const u8, link: []const u8 },
    /// `run-as-user <root>`: starts the installed launcher as the signed-in
    /// user. From an elevated installer the desktop's shell starts it, so
    /// the app never runs as administrator; 1 when it fails.
    run_as_user: []const u8,
    /// `webview2-bootstrapper <file>`: downloads Microsoft's Evergreen
    /// WebView2 bootstrapper over HTTPS to <file>; 1 when it fails.
    webview2_bootstrapper: []const u8,
};

const helper_no: u8 = 0;
const helper_yes: u8 = 1;
const helper_usage: u8 = 3;

/// Microsoft's permanent link to the Evergreen WebView2 bootstrapper
/// (MicrosoftEdgeWebview2Setup.exe), the one Tauri's installer fetches.
pub const webview2_bootstrapper_url = "https://go.microsoft.com/fwlink/p/?LinkId=2124703";

pub fn parseHelper(args: []const []const u8) ?Helper {
    if (args.len == 0) return null;
    const verb = args[0];
    const rest = args[1..];
    for (rest) |argument| if (argument.len == 0) return null;
    if (std.mem.eql(u8, verb, "running") and rest.len == 1 and isAbsolute(rest[0])) return .{ .running = rest[0] };
    if (std.mem.eql(u8, verb, "owner") and rest.len == 3 and isAbsolute(rest[0]) and isAbsolute(rest[2]))
        return .{ .owner = .{ .root = rest[0], .bundle_id = rest[1], .manifest = rest[2] } };
    if (std.mem.eql(u8, verb, "shortcut") and rest.len == 2 and isAbsolute(rest[0]) and isAbsolute(rest[1])) return .{ .shortcut = .{ .root = rest[0], .link = rest[1] } };
    if (std.mem.eql(u8, verb, "run-as-user") and rest.len == 1 and isAbsolute(rest[0])) return .{ .run_as_user = rest[0] };
    if (std.mem.eql(u8, verb, "webview2-bootstrapper") and rest.len == 1 and isAbsolute(rest[0])) return .{ .webview2_bootstrapper = rest[0] };
    return null;
}

fn isAbsolute(path: []const u8) bool {
    return std.fs.path.isAbsoluteWindows(path);
}

fn runHelper(context: *Context, helper: Helper) u8 {
    switch (helper) {
        // A process list that cannot be read counts as running: the
        // installer asks the user rather than replace files in use.
        .running => |root| return if (appRunning(context, root) catch true) helper_yes else helper_no,
        .owner => |owner| return switch (folderOwner(context, owner.root, owner.bundle_id, owner.manifest)) {
            .free, .this_app => helper_no,
            .other_app => helper_yes,
        },
        .shortcut => |shortcut| {
            writeInstalledShortcut(context, shortcut.root, shortcut.link) catch return helper_yes;
            return helper_no;
        },
        .run_as_user => |root| {
            runInstalledAsUser(context, root) catch return helper_yes;
            return helper_no;
        },
        .webview2_bootstrapper => |file| {
            const file_w = wide(context.gpa, file) catch return helper_yes;
            _ = win.DeleteFileW(file_w);
            const url_w = std.unicode.utf8ToUtf16LeStringLiteral(webview2_bootstrapper_url);
            return if (win.URLDownloadToFileW(null, url_w, file_w, 0, null) == 0) helper_no else helper_yes;
        },
    }
}

const FolderOwner = enum { free, this_app, other_app };

/// Any foreign image protects the folder, even when the current image
/// belongs to this app. Only the current image can establish ownership.
fn folderOwner(context: *Context, root_path: []const u8, bundle_id: []const u8, manifest_path: []const u8) FolderOwner {
    const io = context.io;
    const root = std.Io.Dir.cwd().openDir(io, root_path, .{}) catch |err| return switch (err) {
        error.FileNotFound => .free,
        else => .other_app,
    };
    defer root.close(io);

    var owner: FolderOwner = .free;
    for ([_][]const u8{ install_switch.current, install_switch.staged, install_switch.previous }) |name| {
        // Opening a junction without following it can expose an empty
        // directory on Windows. Check the entry itself first. Zig reports
        // reparse points as symlinks or unknown, never plain directories.
        const stat = root.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return .other_app,
        };
        if (stat.kind != .directory) return .other_app;
        const current = std.mem.eql(u8, name, install_switch.current);
        const image = root.openDir(io, name, .{ .iterate = current, .follow_symlinks = false }) catch return .other_app;
        defer image.close(io);
        if (imageBundle(context, image)) |id| {
            if (!std.mem.eql(u8, id, bundle_id)) return .other_app;
            if (current) owner = .this_app;
        } else if (current) {
            owner = remnantOwner(context, image, manifest_path) catch return .other_app;
        }
    }
    return owner;
}

fn imageBundle(context: *Context, image: std.Io.Dir) ?[]const u8 {
    const bytes = image.readFileAlloc(context.io, install_config.file_name, context.gpa, .limited(install_config.max_config_bytes)) catch return null;
    const parsed = install_config.parse(context.gpa, bytes) catch return null;
    return parsed.value.bundle_id;
}

/// An empty tree needs no manifest. Otherwise all files must match
/// packaged paths under Windows case and separator rules, including at
/// least one file under bin\. Shared names such as README.txt alone
/// cannot identify an app.
fn remnantOwner(context: *Context, app: std.Io.Dir, manifest_path: []const u8) !FolderOwner {
    var walker = try app.walk(context.gpa);
    defer walker.deinit();
    var files: ?std.StringHashMapUnmanaged(void) = null;
    var has_bin_file = false;
    while (try walker.next(context.io)) |entry| {
        if (entry.kind == .directory) continue;
        if (entry.kind != .file) return .other_app;
        if (files == null) files = try readImageManifest(context, manifest_path);
        if (!files.?.contains(try imagePathKey(context.gpa, entry.path))) return .other_app;
        if (std.ascii.startsWithIgnoreCase(entry.path, "bin" ++ std.fs.path.sep_str)) has_bin_file = true;
    }
    if (files == null) return .free;
    return if (has_bin_file) .this_app else .other_app;
}

fn readImageManifest(context: *Context, manifest_path: []const u8) !std.StringHashMapUnmanaged(void) {
    const manifest = try std.Io.Dir.cwd().openFile(context.io, manifest_path, .{ .allow_directory = false });
    defer manifest.close(context.io);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var reader = manifest.reader(context.io, &buffer);
    var files: std.StringHashMapUnmanaged(void) = .empty;
    while (reader.interface.takeSentinel(0)) |path| {
        if (path.len == 0) return error.InvalidImageManifest;
        try files.put(context.gpa, try imagePathKey(context.gpa, path), {});
    } else |err| switch (err) {
        error.EndOfStream => if (reader.interface.bufferedLen() != 0) return error.InvalidImageManifest,
        else => return err,
    }
    return files;
}

/// Use Windows' case mapping for both sides, including non-ASCII names.
fn imagePathKey(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const units = try std.unicode.wtf8ToWtf16LeAlloc(arena, path);
    for (units) |*unit| unit.* = if (unit.* == '\\') '/' else std.os.windows.toUpperWtf16(unit.*);
    return std.mem.sliceAsBytes(units);
}

/// The shortcut the earlier setup program wrote: to the launcher, in the
/// install folder, with the app's icon, display name and AppUserModelID.
fn writeInstalledShortcut(context: *Context, root_path: []const u8, link_path: []const u8) !void {
    var root = try std.Io.Dir.cwd().openDir(context.io, root_path, .{});
    defer root.close(context.io);
    const config = try readInstalledConfig(context, root);
    const launcher_path = try launcherPath(context.gpa, root_path, config.name);
    const icon_path = if (config.icon.len > 0)
        try std.fs.path.join(context.gpa, &.{ root_path, install_switch.current, config.icon })
    else
        launcher_path;
    try createShortcut(context.gpa, link_path, launcher_path, root_path, icon_path, config.display_name, config.bundle_id);
}

fn runInstalledAsUser(context: *Context, root_path: []const u8) !void {
    var root = try std.Io.Dir.cwd().openDir(context.io, root_path, .{});
    defer root.close(context.io);
    const config = try readInstalledConfig(context, root);
    const launcher_path = try launcherPath(context.gpa, root_path, config.name);
    if (!win.isElevated()) {
        const process = try startProcess(context.gpa, launcher_path, &.{});
        _ = win.AllowSetForegroundWindow(process.dwProcessId);
        _ = win.CloseHandle(process.hThread);
        _ = win.CloseHandle(process.hProcess);
        return;
    }
    // An elevated process starts others elevated. The desktop's shell runs
    // as the signed-in user, so it starts the launcher on our behalf.
    if (!win.shellExecuteAsDesktopUser(try wide(context.gpa, launcher_path), try wide(context.gpa, root_path))) return error.ShellExecuteFailed;
}

// ---------------------------------------------------------------------------
// Uninstall (installations the earlier setup program made)

fn uninstall(context: *Context, own_path: []const u8) !u8 {
    const root_path = std.fs.path.dirname(own_path) orelse return error.InvalidInstallRoot;
    var root = try std.Io.Dir.cwd().openDir(context.io, root_path, .{});
    defer root.close(context.io);
    const config = try readInstalledConfig(context, root);
    context.title = config.display_name;
    // Removing an installation for all users takes an administrator; the
    // elevated copy asks the question below.
    if (installedScope(config.bundle_id, root_path) == .machine and !win.isElevated()) return relaunchElevated(context, own_path);

    if (!context.silent) {
        const text = try std.fmt.allocPrint(context.gpa, "Remove {s} from this computer? Your documents and app data are kept.", .{config.display_name});
        if (messageBox(context, text, win.MB_YESNO | win.MB_ICONQUESTION) != win.IDYES) return exit_cancelled;
    }
    while (try appRunning(context, root_path)) {
        if (context.silent) return exit_app_running;
        const text = try std.fmt.allocPrint(context.gpa, "{s} is running. Close it, then choose Retry to continue.", .{config.display_name});
        if (messageBox(context, text, win.MB_RETRYCANCEL | win.MB_ICONQUESTION) != win.IDRETRY) return exit_cancelled;
    }

    // This program runs from the folder it removes, so a copy in the
    // temporary directory finishes the job once this process exits.
    var temp_buffer: [win.MAX_PATH_WIDE]u16 = undefined;
    const temp_len = win.GetTempPathW(temp_buffer.len, &temp_buffer);
    if (temp_len == 0 or temp_len >= temp_buffer.len) return error.NoTempDirectory;
    const temp_dir = try std.unicode.wtf16LeToWtf8Alloc(context.gpa, temp_buffer[0..temp_len]);
    const helper = try std.fmt.allocPrint(context.gpa, "{s}{s}-uninstall-{d}.exe", .{ temp_dir, config.bundle_id, win.GetCurrentProcessId() });
    if (win.CopyFileW(try wide(context.gpa, own_path), try wide(context.gpa, helper), 0) == 0) return error.UninstallHelperCopyFailed;
    const helper_args = try std.fmt.allocPrint(context.gpa, "--uninstall-finish \"{s}\" {d}{s}", .{ root_path, win.GetCurrentProcessId(), if (context.silent) " --silent" else "" });
    const process = try startProcess(context.gpa, helper, try wideSlice(context.gpa, helper_args));
    _ = win.CloseHandle(process.hThread);
    _ = win.CloseHandle(process.hProcess);
    return exit_ok;
}

fn uninstallFinish(context: *Context, args: []const []const u8) !u8 {
    if (args.len < 2) return error.InvalidArguments;
    const root_path = args[0];
    const parent = std.fmt.parseInt(win.DWORD, args[1], 10) catch return error.InvalidArguments;
    if (win.OpenProcess(win.SYNCHRONIZE, 0, parent)) |handle| {
        _ = win.WaitForSingleObject(handle, 10_000);
        _ = win.CloseHandle(handle);
    }
    if (!std.fs.path.isAbsolute(root_path)) return error.InvalidInstallRoot;
    var root = try std.Io.Dir.cwd().openDir(context.io, root_path, .{});
    const config = readInstalledConfig(context, root) catch |err| {
        root.close(context.io);
        return err;
    };
    root.close(context.io);
    context.title = config.display_name;

    var uninstall_key_buffer: [512]u8 = undefined;
    const uninstall_key = try install_config.uninstallKey(&uninstall_key_buffer, config.bundle_id);
    // Read before the uninstall entry that records it goes.
    const hive = hiveFor(installedScope(config.bundle_id, root_path));
    if (try queryRegistryString(context.gpa, hive, uninstall_key, "NativeSdkShortcut")) |shortcut| deleteFileIfPresent(context.gpa, shortcut);
    for (config.registry_cleanup) |entry| {
        if (entry.name) |name| {
            if (entry.if_value) |expected| {
                if (try queryRegistryString(context.gpa, hive, entry.key, name)) |current| {
                    if (std.mem.eql(u8, current, expected)) deleteRegistryValue(context.gpa, hive, entry.key, name);
                }
            } else deleteRegistryValue(context.gpa, hive, entry.key, name);
        } else deleteRegistryTree(context.gpa, hive, entry.key);
    }
    if (config.registry_cleanup.len > 0) win.SHChangeNotify(win.SHCNE_ASSOCCHANGED, win.SHCNF_IDLIST, null, null);
    deleteRegistryTree(context.gpa, hive, uninstall_key);

    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        std.Io.Dir.cwd().deleteTree(context.io, root_path) catch |err| {
            if (attempt == 40) return err;
            win.Sleep(250);
            continue;
        };
        break;
    }
    scheduleSelfDelete(context.gpa);
    return exit_ok;
}

/// Runs this program again with the same arguments through the UAC
/// prompt, waits for it, and answers its exit code. A declined prompt
/// cancels without a message.
fn relaunchElevated(context: *Context, own_path: []const u8) !u8 {
    const tail = commandLineTail(std.mem.span(win.GetCommandLineW()));
    const parameters = try context.gpa.allocSentinel(u16, tail.len, 0);
    @memcpy(parameters, tail);
    const process = win.startElevated(try wide(context.gpa, own_path), parameters.ptr) catch |err| switch (err) {
        error.ElevationCancelled => return exit_cancelled,
        error.ElevationFailed => return err,
    };
    defer _ = win.CloseHandle(process);
    _ = win.WaitForSingleObject(process, win.INFINITE);
    var code: win.DWORD = exit_failed;
    if (win.GetExitCodeProcess(process, &code) == 0) return exit_failed;
    return std.math.cast(u8, code) orelse exit_failed;
}

fn hiveFor(scope: Scope) win.HKEY {
    return switch (scope) {
        .user => win.HKEY_CURRENT_USER,
        .machine => win.HKEY_LOCAL_MACHINE,
    };
}

/// The scope of the installation at `root_path`, as the registry records
/// it. The installed configuration does not say: an update replaces it
/// with the update archive's, which is the same for both scopes.
fn installedScope(bundle_id: []const u8, root_path: []const u8) Scope {
    return if (machine.isMachineInstall(bundle_id, root_path)) .machine else .user;
}

/// The uninstall helper runs from the temporary directory and cannot
/// delete its own image while it runs; a hidden command prompt removes it
/// a moment after this process exits.
fn scheduleSelfDelete(allocator: std.mem.Allocator) void {
    const own_path = ownPath(allocator) catch return;
    var system_buffer: [win.MAX_PATH_WIDE]u16 = undefined;
    const system_len = win.GetSystemDirectoryW(&system_buffer, system_buffer.len);
    if (system_len == 0 or system_len >= system_buffer.len) return;
    const system_dir = std.unicode.wtf16LeToWtf8Alloc(allocator, system_buffer[0..system_len]) catch return;
    const shell = std.fmt.allocPrint(allocator, "{s}\\cmd.exe", .{system_dir}) catch return;
    const command = std.fmt.allocPrint(allocator, "/d /c \"ping -n 3 127.0.0.1 >nul & del /f /q \"{s}\"\"", .{own_path}) catch return;
    const arguments = wideSlice(allocator, command) catch return;
    const process = startProcessWithFlags(allocator, shell, arguments, win.CREATE_NO_WINDOW) catch return;
    _ = win.CloseHandle(process.hThread);
    _ = win.CloseHandle(process.hProcess);
}

// ---------------------------------------------------------------------------
// Shared

fn readInstalledConfig(context: *Context, root: std.Io.Dir) !InstallConfig {
    const bytes = try root.readFileAlloc(context.io, install_switch.current ++ "/" ++ install_config.file_name, context.gpa, .limited(install_config.max_config_bytes));
    const parsed = try install_config.parse(context.gpa, bytes);
    return parsed.value;
}

fn launcherPath(allocator: std.mem.Allocator, root_path: []const u8, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}\\{s}.exe", .{ root_path, name });
}

/// Whether any process runs an executable from <root>\app\.
fn appRunning(context: *Context, root_path: []const u8) !bool {
    const prefix = try std.fmt.allocPrint(context.gpa, "{s}\\{s}\\", .{ root_path, install_switch.current });
    const prefix_w = try std.unicode.wtf8ToWtf16LeAlloc(context.gpa, prefix);
    var pids: [4096]win.DWORD = undefined;
    var needed: win.DWORD = 0;
    if (win.K32EnumProcesses(&pids, @sizeOf(@TypeOf(pids)), &needed) == 0) return false;
    const count = needed / @sizeOf(win.DWORD);
    const self = win.GetCurrentProcessId();
    for (pids[0..count]) |pid| {
        if (pid == 0 or pid == self) continue;
        const handle = win.OpenProcess(win.PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) orelse continue;
        defer _ = win.CloseHandle(handle);
        var image: [win.MAX_PATH_WIDE]u16 = undefined;
        var image_len: win.DWORD = image.len;
        if (win.QueryFullProcessImageNameW(handle, 0, &image, &image_len) == 0) continue;
        if (startsWithIgnoreCaseWide(image[0..image_len], prefix_w)) return true;
    }
    return false;
}

fn startsWithIgnoreCaseWide(value: []const u16, prefix: []const u16) bool {
    if (value.len < prefix.len) return false;
    for (value[0..prefix.len], prefix) |a, b| {
        if (lowerWide(a) != lowerWide(b)) return false;
    }
    return true;
}

fn lowerWide(unit: u16) u16 {
    return if (unit >= 'A' and unit <= 'Z') unit + 32 else unit;
}

/// The arguments part of a Windows command line: everything after the
/// program name, as the shell quoted it.
pub fn commandLineTail(line: []const u16) []const u16 {
    var index: usize = 0;
    if (index < line.len and line[index] == '"') {
        index += 1;
        while (index < line.len and line[index] != '"') index += 1;
        if (index < line.len) index += 1;
    } else {
        while (index < line.len and line[index] != ' ' and line[index] != '\t') index += 1;
    }
    while (index < line.len and (line[index] == ' ' or line[index] == '\t')) index += 1;
    return line[index..];
}

fn startProcess(allocator: std.mem.Allocator, executable: []const u8, arguments: []const u16) !win.PROCESS_INFORMATION {
    return startProcessWithFlags(allocator, executable, arguments, 0);
}

fn startProcessWithFlags(allocator: std.mem.Allocator, executable: []const u8, arguments: []const u16, flags: win.DWORD) !win.PROCESS_INFORMATION {
    const executable_w = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, executable);
    var command: std.ArrayList(u16) = .empty;
    try command.append(allocator, '"');
    try command.appendSlice(allocator, executable_w);
    try command.append(allocator, '"');
    if (arguments.len > 0) {
        try command.append(allocator, ' ');
        try command.appendSlice(allocator, arguments);
    }
    try command.append(allocator, 0);
    const command_line: [:0]u16 = command.items[0 .. command.items.len - 1 :0];
    var startup: win.STARTUPINFOW = .{};
    var process: win.PROCESS_INFORMATION = undefined;
    if (win.CreateProcessW(executable_w.ptr, command_line.ptr, null, null, 0, win.CREATE_UNICODE_ENVIRONMENT | flags, null, null, &startup, &process) == 0) return error.ProcessStartFailed;
    return process;
}

fn ownPath(allocator: std.mem.Allocator) ![]const u8 {
    var buffer: [win.MAX_PATH_WIDE]u16 = undefined;
    const length = win.GetModuleFileNameW(null, &buffer, buffer.len);
    if (length == 0 or length >= buffer.len) return error.OwnPathUnavailable;
    return std.unicode.wtf16LeToWtf8Alloc(allocator, buffer[0..length]);
}

/// A NUL-terminated wide copy of a WTF-8 string, for Win32 parameters.
fn wide(allocator: std.mem.Allocator, value: []const u8) ![*:0]const u16 {
    return (try std.unicode.wtf8ToWtf16LeAllocZ(allocator, value)).ptr;
}

fn wideSlice(allocator: std.mem.Allocator, value: []const u8) ![]u16 {
    return std.unicode.wtf8ToWtf16LeAlloc(allocator, value);
}

fn deleteFileIfPresent(allocator: std.mem.Allocator, path: []const u8) void {
    const path_w = wide(allocator, path) catch return;
    _ = win.DeleteFileW(path_w);
}

fn queryRegistryString(allocator: std.mem.Allocator, hive: win.HKEY, key_path: []const u8, name: []const u8) !?[]const u8 {
    var key: win.HKEY = undefined;
    if (win.RegOpenKeyExW(hive, try wide(allocator, key_path), 0, win.KEY_READ, &key) != win.ERROR_SUCCESS) return null;
    defer _ = win.RegCloseKey(key);
    const name_w: ?[*:0]const u16 = if (name.len == 0) null else try wide(allocator, name);
    var kind: win.DWORD = 0;
    var size: win.DWORD = 0;
    if (win.RegQueryValueExW(key, name_w, null, &kind, null, &size) != win.ERROR_SUCCESS or kind != win.REG_SZ) return null;
    const units = try allocator.alloc(u16, size / 2 + 1);
    var read_size: win.DWORD = @intCast(units.len * 2);
    if (win.RegQueryValueExW(key, name_w, null, &kind, std.mem.sliceAsBytes(units).ptr, &read_size) != win.ERROR_SUCCESS) return null;
    var length: usize = read_size / 2;
    while (length > 0 and units[length - 1] == 0) length -= 1;
    return try std.unicode.wtf16LeToWtf8Alloc(allocator, units[0..length]);
}

/// Deletes one value, and then the key itself when nothing is left in it
/// (an extension key the app created only for its association).
fn deleteRegistryValue(allocator: std.mem.Allocator, hive: win.HKEY, key_path: []const u8, name: []const u8) void {
    const key_w = wide(allocator, key_path) catch return;
    var key: win.HKEY = undefined;
    if (win.RegOpenKeyExW(hive, key_w, 0, win.KEY_READ | win.KEY_WRITE, &key) != win.ERROR_SUCCESS) return;
    const name_w: ?[*:0]const u16 = if (name.len == 0) null else (wide(allocator, name) catch {
        _ = win.RegCloseKey(key);
        return;
    });
    _ = win.RegDeleteValueW(key, name_w);
    var subkeys: win.DWORD = 1;
    var values: win.DWORD = 1;
    const queried = win.RegQueryInfoKeyW(key, null, null, null, &subkeys, null, null, &values, null, null, null, null);
    _ = win.RegCloseKey(key);
    if (queried == win.ERROR_SUCCESS and subkeys == 0 and values == 0) _ = win.RegDeleteKeyW(hive, key_w);
}

fn deleteRegistryTree(allocator: std.mem.Allocator, hive: win.HKEY, key_path: []const u8) void {
    const key_w = wide(allocator, key_path) catch return;
    _ = win.RegDeleteTreeW(hive, key_w);
}

fn createShortcut(allocator: std.mem.Allocator, link_path: []const u8, target: []const u8, working_directory: []const u8, icon: []const u8, description: []const u8, app_user_model_id: []const u8) !void {
    const initialized = win.CoInitializeEx(null, win.COINIT_APARTMENTTHREADED);
    defer if (initialized >= 0) win.CoUninitialize();
    var link_object: ?*anyopaque = null;
    if (win.CoCreateInstance(&win.CLSID_ShellLink, null, win.CLSCTX_INPROC_SERVER, &win.IID_IShellLinkW, &link_object) < 0) return error.ShortcutFailed;
    const link: *win.IShellLinkW = @ptrCast(@alignCast(link_object.?));
    defer _ = link.vtable.unknown.Release(link);
    if (link.vtable.SetPath(link, try wide(allocator, target)) < 0) return error.ShortcutFailed;
    _ = link.vtable.SetWorkingDirectory(link, try wide(allocator, working_directory));
    _ = link.vtable.SetIconLocation(link, try wide(allocator, icon), 0);
    _ = link.vtable.SetDescription(link, try wide(allocator, description));

    // The shortcut and the running app share an AppUserModelID, so the
    // taskbar groups the app's windows under this shortcut and pins it.
    var store_object: ?*anyopaque = null;
    if (link.vtable.unknown.QueryInterface(link, &win.IID_IPropertyStore, &store_object) >= 0) {
        const store: *win.IPropertyStore = @ptrCast(@alignCast(store_object.?));
        defer _ = store.vtable.unknown.Release(store);
        const id_w = try wide(allocator, app_user_model_id);
        var value: win.PROPVARIANT = .{ .vt = win.VT_LPWSTR };
        value.value[0] = @intFromPtr(id_w);
        if (store.vtable.SetValue(store, &win.PKEY_AppUserModel_ID, &value) >= 0) _ = store.vtable.Commit(store);
    }

    var persist_object: ?*anyopaque = null;
    if (link.vtable.unknown.QueryInterface(link, &win.IID_IPersistFile, &persist_object) < 0) return error.ShortcutFailed;
    const persist: *win.IPersistFile = @ptrCast(@alignCast(persist_object.?));
    defer _ = persist.vtable.unknown.Release(persist);
    if (persist.vtable.Save(persist, try wide(allocator, link_path), 1) < 0) return error.ShortcutFailed;
}

fn messageBox(context: *Context, text: []const u8, flags: u32) i32 {
    const text_w = wide(context.gpa, text) catch return 0;
    const title_w = wide(context.gpa, context.title) catch return 0;
    return win.MessageBoxW(null, text_w, title_w, flags | win.MB_SETFOREGROUND);
}

fn fail(context: *Context, comptime format: []const u8, args: anytype) u8 {
    if (!context.silent) {
        const text = std.fmt.allocPrint(context.gpa, format, args) catch return exit_failed;
        _ = messageBox(context, text, win.MB_OK | win.MB_ICONERROR);
    }
    return exit_failed;
}

fn hasFlag(args: []const []const u8, flag: []const u8) bool {
    for (args) |argument| {
        if (std.mem.eql(u8, argument, flag)) return true;
    }
    return false;
}

test "the command-line tail keeps the arguments as the shell quoted them" {
    const line = std.unicode.utf8ToUtf16LeStringLiteral("\"C:\\Program Files\\Demo\\demo.exe\"  \"C:\\Docs\\a b.txt\" --flag");
    const tail = commandLineTail(line);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("\"C:\\Docs\\a b.txt\" --flag"), tail);
    try std.testing.expectEqual(@as(usize, 0), commandLineTail(std.unicode.utf8ToUtf16LeStringLiteral("demo.exe")).len);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("x"), commandLineTail(std.unicode.utf8ToUtf16LeStringLiteral("demo.exe\tx")));
}

test "process image paths match the install folder case-insensitively" {
    const prefix = std.unicode.utf8ToUtf16LeStringLiteral("C:\\Users\\Me\\AppData\\Local\\Programs\\Demo\\app\\");
    try std.testing.expect(startsWithIgnoreCaseWide(std.unicode.utf8ToUtf16LeStringLiteral("c:\\users\\me\\appdata\\local\\programs\\demo\\APP\\bin\\demo.exe"), prefix));
    try std.testing.expect(!startsWithIgnoreCaseWide(std.unicode.utf8ToUtf16LeStringLiteral("C:\\Users\\Me\\AppData\\Local\\Programs\\Demo\\app.prev\\bin\\demo.exe"), prefix));
}

test "installer helper verbs take absolute paths and exact arguments" {
    const running = parseHelper(&.{ "running", "C:\\Users\\Me\\AppData\\Local\\Programs\\Acme Notes" }).?;
    try std.testing.expectEqualStrings("C:\\Users\\Me\\AppData\\Local\\Programs\\Acme Notes", running.running);
    const owner = parseHelper(&.{ "owner", "D:\\Apps\\Notes", "dev.example.notes", "C:\\Temp Dir\\image.files" }) orelse return error.InvalidOwnerArguments;
    try std.testing.expectEqualStrings("dev.example.notes", owner.owner.bundle_id);
    try std.testing.expectEqualStrings("C:\\Temp Dir\\image.files", owner.owner.manifest);
    const shortcut = parseHelper(&.{ "shortcut", "C:\\Program Files\\Acme Notes", "C:\\ProgramData\\Microsoft\\Windows\\Start Menu\\Programs\\Acme Notes\\Acme Notes.lnk" }).?;
    try std.testing.expectEqualStrings("C:\\Program Files\\Acme Notes", shortcut.shortcut.root);
    try std.testing.expect(parseHelper(&.{ "run-as-user", "\\\\server\\share\\Acme" }) != null);
    try std.testing.expect(parseHelper(&.{ "webview2-bootstrapper", "C:\\Temp\\nsis\\MicrosoftEdgeWebview2Setup.exe" }) != null);

    try std.testing.expect(parseHelper(&.{}) == null);
    try std.testing.expect(parseHelper(&.{"running"}) == null);
    try std.testing.expect(parseHelper(&.{ "running", "relative\\root" }) == null);
    try std.testing.expect(parseHelper(&.{ "running", "C:\\A", "extra" }) == null);
    try std.testing.expect(parseHelper(&.{ "owner", "C:\\A", "", "C:\\image.files" }) == null);
    try std.testing.expect(parseHelper(&.{ "owner", "C:\\A", "id" }) == null);
    try std.testing.expect(parseHelper(&.{ "owner", "C:\\A", "id", "relative.files" }) == null);
    try std.testing.expect(parseHelper(&.{ "shortcut", "C:\\A", "link.lnk" }) == null);
    try std.testing.expect(parseHelper(&.{ "download", "C:\\A" }) == null);
}

test "a folder belongs to another app when its install image names another bundle id" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var context: Context = .{ .gpa = arena_state.allocator(), .io = std.testing.io, .silent = true, .title = "test" };
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-installer-helper-owner";
    const missing = root ++ "/missing.files";
    try cwd.deleteTree(context.io, root);
    defer cwd.deleteTree(context.io, root) catch {};
    // A folder that does not exist yet, or holds no install image.
    try std.testing.expectEqual(FolderOwner.free, folderOwner(&context, root, "dev.example.notes", missing));
    try cwd.createDirPath(context.io, root ++ "/docs");
    try std.testing.expectEqual(FolderOwner.free, folderOwner(&context, root, "dev.example.notes", missing));

    // Neither an empty tree nor a readable configuration needs a manifest.
    try cwd.createDirPath(context.io, root ++ "/app");
    try std.testing.expectEqual(FolderOwner.free, folderOwner(&context, root, "dev.example.notes", missing));
    try cwd.writeFile(context.io, .{ .sub_path = root ++ "/app/" ++ install_config.file_name, .data = notes_config });
    try std.testing.expectEqual(FolderOwner.this_app, folderOwner(&context, root, "dev.example.notes", missing));
    try std.testing.expectEqual(FolderOwner.other_app, folderOwner(&context, root, "dev.example.other", missing));

    // Without app\, a staged or previous version of another app.
    try cwd.deleteTree(context.io, root ++ "/app");
    try cwd.createDirPath(context.io, root ++ "/app.next");
    try std.testing.expectEqual(FolderOwner.free, folderOwner(&context, root, "dev.example.notes", missing));
    try cwd.writeFile(context.io, .{ .sub_path = root ++ "/app.next/" ++ install_config.file_name, .data = other_config });
    try std.testing.expectEqual(FolderOwner.other_app, folderOwner(&context, root, "dev.example.notes", missing));
    try std.testing.expectEqual(FolderOwner.free, folderOwner(&context, root, "dev.example.other", missing));
}

const notes_config =
    \\{"bundle_id":"dev.example.notes","name":"notes","display_name":"Acme Notes","version":"1.2.3","executable":"notes.exe"}
;

const other_config =
    \\{"bundle_id":"dev.example.other","name":"other","display_name":"Other","version":"1.0.0","executable":"other.exe"}
;
const test_manifest = "bin/notes.exe\x00native-install.json\x00README.txt\x00resources/dist/index.html\x00" ++
    "resources\\中文 空格\\ÜBER.TXT\x00binary/tool.exe\x00resources/bin/tool.exe\x00";

fn expectNotesOwner(dir: std.Io.Dir, expected: FolderOwner) !void {
    try std.testing.expectEqual(expected, try notesOwner(dir));
}

fn notesOwner(dir: std.Io.Dir) !FolderOwner {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var context: Context = .{ .gpa = arena, .io = io, .silent = true, .title = "test" };
    const root = try dir.realPathFileAlloc(io, ".", arena);
    const manifest = try std.fs.path.join(arena, &.{ root, "image.files" });
    return folderOwner(&context, root, "dev.example.notes", manifest);
}

test "image directories cannot be symbolic links, even to this app" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "target");
    try tmp.dir.writeFile(io, .{ .sub_path = "target/" ++ install_config.file_name, .data = notes_config });
    try tmp.dir.writeFile(io, .{ .sub_path = "image.files", .data = test_manifest });
    var owners: [3]FolderOwner = undefined;
    for ([_][]const u8{ install_switch.current, install_switch.staged, install_switch.previous }, &owners) |name, *owner| {
        try tmp.dir.symLink(io, "target", name, .{ .is_directory = true });
        owner.* = try notesOwner(tmp.dir);
        try tmp.dir.deleteFile(io, name);
    }
    try std.testing.expectEqualSlices(FolderOwner, &.{ .other_app, .other_app, .other_app }, &owners);
}

test "an empty app tree still checks staged and previous images" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "image.files", .data = test_manifest });
    try tmp.dir.writeFile(io, .{ .sub_path = "app", .data = "not a directory" });
    try expectNotesOwner(tmp.dir, .other_app);
    try tmp.dir.deleteFile(io, "app");
    try tmp.dir.createDirPath(io, "app");
    try expectNotesOwner(tmp.dir, .free);
    try tmp.dir.createDirPath(io, "app/bin/empty/nested");
    try expectNotesOwner(tmp.dir, .free);
    for ([_][]const u8{ install_switch.staged, install_switch.previous }) |name| {
        const image = try tmp.dir.createDirPathOpen(io, name, .{});
        defer image.close(io);
        try image.writeFile(io, .{ .sub_path = install_config.file_name, .data = other_config });
        try expectNotesOwner(tmp.dir, .other_app);
        try image.deleteFile(io, install_config.file_name);
        try expectNotesOwner(tmp.dir, .free);
    }
}

test "empty subdirectories are free without a manifest" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "app/bin/empty/nested");
    try expectNotesOwner(tmp.dir, .free);
    try tmp.dir.writeFile(io, .{ .sub_path = "app/bin/notes.exe", .data = "old" });
    try expectNotesOwner(tmp.dir, .other_app);
}

fn expectForeignImageRejected(name: []const u8, current: enum { configured, remnant }) !void {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "app/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "image.files", .data = test_manifest });
    switch (current) {
        .configured => try tmp.dir.writeFile(io, .{ .sub_path = "app/" ++ install_config.file_name, .data = notes_config }),
        .remnant => try tmp.dir.writeFile(io, .{ .sub_path = "app/bin/notes.exe", .data = "old" }),
    }
    try expectNotesOwner(tmp.dir, .this_app);
    const sibling = try tmp.dir.createDirPathOpen(io, name, .{});
    defer sibling.close(io);
    try sibling.writeFile(io, .{ .sub_path = install_config.file_name, .data = other_config });
    try expectNotesOwner(tmp.dir, .other_app);
}

test "a configured app cannot override a foreign app.next" {
    try expectForeignImageRejected(install_switch.staged, .configured);
}

test "a configured app cannot override a foreign app.prev" {
    try expectForeignImageRejected(install_switch.previous, .configured);
}

test "a matching remnant cannot override a foreign app.next" {
    try expectForeignImageRejected(install_switch.staged, .remnant);
}

test "a matching remnant cannot override a foreign app.prev" {
    try expectForeignImageRejected(install_switch.previous, .remnant);
}

fn expectGenericFilesRejected(comptime path: []const u8) !void {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, std.fs.path.dirnamePosix("app/" ++ path).?);
    try tmp.dir.writeFile(io, .{ .sub_path = "app/" ++ path, .data = "data" });
    try tmp.dir.writeFile(io, .{ .sub_path = "image.files", .data = test_manifest });
    try expectNotesOwner(tmp.dir, .other_app);
}

test "a packaged README alone does not identify the app" {
    try expectGenericFilesRejected("README.txt");
}

test "a packaged frontend page alone does not identify the app" {
    try expectGenericFilesRejected("resources/dist/index.html");
}

test "a bin prefix outside the bin directory does not identify the app" {
    try expectGenericFilesRejected("binary/tool.exe");
}

test "a nested bin directory does not identify the app" {
    try expectGenericFilesRejected("resources/bin/tool.exe");
}

test "a leftover executable belongs to the app only if every file is in the image" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "app/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "app/bin/notes.exe", .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "image.files", .data = test_manifest });
    try expectNotesOwner(tmp.dir, .this_app);
    try tmp.dir.writeFile(io, .{ .sub_path = "app/notes.exe", .data = "same name, different path" });
    try expectNotesOwner(tmp.dir, .other_app);
}

test "image paths use Windows casing and separators and preserve spaces" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "app/BIN");
    try tmp.dir.writeFile(io, .{ .sub_path = "app/BIN/NOTES.EXE", .data = "old" });
    try tmp.dir.createDirPath(io, "app/Resources/中文 空格");
    try tmp.dir.writeFile(io, .{ .sub_path = "app/Resources/中文 空格/über.txt", .data = "data" });
    try tmp.dir.writeFile(io, .{ .sub_path = "image.files", .data = test_manifest });
    try expectNotesOwner(tmp.dir, .this_app);
}

test "a broken configuration and generic files need a matching bin file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "app");
    try tmp.dir.writeFile(io, .{ .sub_path = "image.files", .data = test_manifest });
    const config = "app/" ++ install_config.file_name;
    try tmp.dir.writeFile(io, .{ .sub_path = config, .data = "broken" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/README.txt", .data = "generic" });
    try expectNotesOwner(tmp.dir, .other_app);
    try tmp.dir.createDirPath(io, "app/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "app/bin/notes.exe", .data = "old" });
    try expectNotesOwner(tmp.dir, .this_app);

    // A readable foreign configuration still outweighs matching paths.
    try tmp.dir.writeFile(io, .{ .sub_path = config, .data = other_config });
    try expectNotesOwner(tmp.dir, .other_app);
}

test "a remnant needs a readable image manifest" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "app/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "app/bin/notes.exe", .data = "old" });
    try expectNotesOwner(tmp.dir, .other_app);
    try tmp.dir.createDirPath(io, "image.files");
    try expectNotesOwner(tmp.dir, .other_app);
    try tmp.dir.deleteDir(io, "image.files");
    try tmp.dir.writeFile(io, .{ .sub_path = "image.files", .data = "bin/notes.exe\x00truncated" });
    try expectNotesOwner(tmp.dir, .other_app);
    try tmp.dir.writeFile(io, .{ .sub_path = "image.files", .data = test_manifest });
    try expectNotesOwner(tmp.dir, .this_app);
}
