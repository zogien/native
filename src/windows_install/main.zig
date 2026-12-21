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
const set_aside = @import("set_aside.zig");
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
        return applyElevated(&context, own_path, args[1..], ElevatedWindows) catch |err| fail(&context, "The update could not be installed ({s}).", .{@errorName(err)});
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
    while (waited < 40 and (appRunning(context, root_path) catch false)) : (waited += 1) win.Sleep(250);
    applyPending(context, root, root_path);
    return startApp(context, root, root_path, &.{});
}

/// Moves a staged version into place while nothing runs from app\
/// (Windows would rename the directory under a running app), and records
/// the outcome for the version that starts to report.
fn applyPending(context: *Context, root: std.Io.Dir, root_path: []const u8) void {
    const installed = readSwitchConfig(context, root) catch null;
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
    // Nothing to switch: no process check (it opens every process's
    // executable) on an ordinary launch.
    if (!install_switch.hasPending(root, context.io)) return;
    if (appRunning(context, root_path) catch true) return;
    const before = if (installed) |config| config.version else "";
    recordSwitch(context, root, before, install_switch.applyStaged(root, context.io));
}

fn recordSwitch(context: *Context, root: std.Io.Dir, before: []const u8, result: anyerror!install_switch.Outcome) void {
    if (before.len == 0) return;
    // Rolling back the backup can fail even though the installed app is
    // back in place. It can still start and report the failed attempt.
    const outcome = result catch blk: {
        root.access(context.io, install_switch.current, .{}) catch return;
        root.access(context.io, install_switch.staged ++ "/" ++ install_switch.staged_marker, .{}) catch return;
        break :blk install_switch.Outcome.busy;
    };
    const after = switch (outcome) {
        .nothing_staged => return,
        .switched => readInstalledConfig(context, root),
        .busy => readImageConfig(context, root, install_switch.staged),
    } catch return;
    const action = if (outcome == .busy) "failed" else "updated";
    const record = std.fmt.allocPrint(context.gpa, "{s} {s} {s}\n", .{ action, before, after.version }) catch return;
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
fn applyElevated(context: *Context, own_path: []const u8, args: []const []const u8, comptime Host: type) !u8 {
    if (args.len < 2) return error.InvalidArguments;
    const pid = std.fmt.parseInt(win.DWORD, args[0], 10) catch return error.InvalidArguments;
    const staging_path = args[1];
    if (!std.fs.path.isAbsolute(staging_path)) return error.InvalidArguments;
    if (!Host.isElevated()) return error.NotElevated;
    const root_path = std.fs.path.dirname(own_path) orelse return error.InvalidInstallRoot;
    var root = try std.Io.Dir.cwd().openDir(context.io, root_path, .{});
    defer root.close(context.io);
    const installed = try readSwitchConfig(context, root);
    context.title = installed.display_name;
    if (!Host.isMachineInstall(installed.bundle_id, root_path)) return error.NotInstalledForAllUsers;
    const guard = Host.acquire(context, pid, root_path, installed.bundle_id) orelse return exit_app_running;
    defer guard.release();

    var staging = try std.Io.Dir.cwd().openDir(context.io, staging_path, .{});
    defer staging.close(context.io);
    try elevated_apply.apply(context.gpa, context.io, root, staging, Host.target);
    Host.refresh(context, root, root_path, installed.name);
    return exit_ok;
}

const ElevatedWindows = struct {
    lock: ?win.HANDLE,

    const isElevated = win.isElevated;
    const isMachineInstall = machine.isMachineInstall;
    const target = feed.currentTarget() orelse @compileError("the launcher targets a Windows architecture the updater supports");
    const refresh = refreshRunningLauncher;

    fn acquire(context: *Context, pid: win.DWORD, root_path: []const u8, bundle_id: []const u8) ?ElevatedWindows {
        const app = win.OpenProcess(win.SYNCHRONIZE, 0, pid);
        defer if (app) |handle| {
            _ = win.CloseHandle(handle);
        };
        // An app that did not quit keeps running, and its release stays staged.
        if (!waitForExit(app, pid, 60_000)) return null;
        var waited: usize = 0;
        while (waited < 40 and (appRunning(context, root_path) catch false)) : (waited += 1) win.Sleep(250);
        // Someone (another user, too) still runs the app from app\.
        if (appRunning(context, root_path) catch true) return null;
        return .{ .lock = switchLock(context.gpa, bundle_id) };
    }

    fn release(self: ElevatedWindows) void {
        if (self.lock) |handle| {
            _ = win.ReleaseMutex(handle);
            _ = win.CloseHandle(handle);
        }
    }
};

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
    /// `running <root>`: exits 1 while any process runs an executable
    /// from any image folder under <root>, 0 otherwise. Files are
    /// compared as Windows resolves them, so a junction, a subst drive or
    /// a short name on either side does not hide the app.
    running: []const u8,
    /// `close <root>`: asks those processes to close through Restart
    /// Manager, as Windows does before an update, and ends the ones still
    /// running after ten seconds. Never touches another program's
    /// process. Exits 0 once none runs, 1 otherwise.
    close: []const u8,
    /// `set-aside <root> <launcher file> <list file>`: moves the image
    /// folders and the launcher into <root>\.native-old\, all or
    /// nothing, retrying for five seconds, and deletes what it can of
    /// them there (set_aside.zig). Exits 0 when nothing of the old version
    /// is left in place; 1 when something could not move, with everything
    /// back in place and the programs Restart Manager finds using the
    /// files written to <list file>, one per line (UTF-16LE); 2 when it
    /// could not try, or could not move everything back (what did not stays
    /// under .native-old).
    set_aside: struct { root: []const u8, launcher: []const u8, list: []const u8 },
    /// `clean-up <root> <bundle id> <user|machine>`: after an uninstall,
    /// deletes what it can of <root>\.native-old\ and the folders left in
    /// place, and schedules the rest: a RunOnce entry for the next sign-in
    /// of the current user, or deletion at the next restart for an
    /// installation for all users. Exits 0 when nothing is left, 1 when
    /// the rest is scheduled, 2 when it could not be.
    clean_up: struct { root: []const u8, bundle_id: []const u8, scope: Scope },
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
const helper_failed: u8 = 2;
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
    if (std.mem.eql(u8, verb, "close") and rest.len == 1 and isAbsolute(rest[0])) return .{ .close = rest[0] };
    if (std.mem.eql(u8, verb, "set-aside") and rest.len == 3 and isAbsolute(rest[0]) and isFileName(rest[1]) and isAbsolute(rest[2]))
        return .{ .set_aside = .{ .root = rest[0], .launcher = rest[1], .list = rest[2] } };
    if (std.mem.eql(u8, verb, "clean-up") and rest.len == 3 and isAbsolute(rest[0])) {
        const scope = std.meta.stringToEnum(Scope, rest[2]) orelse return null;
        return .{ .clean_up = .{ .root = rest[0], .bundle_id = rest[1], .scope = scope } };
    }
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

/// One name directly in a folder: no separators, no `.` or `..`.
fn isFileName(name: []const u8) bool {
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return std.mem.indexOfAny(u8, name, "\\/:") == null;
}

fn runHelper(context: *Context, given: Helper) u8 {
    // Every path below is built from the root, and the moves use `\\?\`
    // paths, which Windows takes literally.
    var helper = given;
    switch (helper) {
        .running, .close => |*root| root.* = fullPath(context.gpa, root.*),
        .set_aside => |*arguments| arguments.root = fullPath(context.gpa, arguments.root),
        .clean_up => |*arguments| arguments.root = fullPath(context.gpa, arguments.root),
        else => {},
    }
    switch (helper) {
        // A process list that cannot be read counts as running: the
        // installer asks the user rather than replace files in use.
        .running => |root| return if (appRunning(context, root) catch true) helper_yes else helper_no,
        .close => |root| return if (closeOwnProcesses(context, root) catch false) helper_no else helper_yes,
        .set_aside => |arguments| return setAsideInstalled(context, arguments.root, arguments.launcher, arguments.list),
        .clean_up => |arguments| return cleanUpAfterUninstall(context, arguments.root, arguments.bundle_id, arguments.scope),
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
    for (image_folders) |name| {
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
    while (appRunning(context, root_path) catch false) {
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

/// Identify the installation before the scope, process and lock checks.
/// Moving any files must wait until those checks have succeeded.
fn readSwitchConfig(context: *Context, root: std.Io.Dir) !InstallConfig {
    return readInstalledConfig(context, root) catch |err| {
        if (!install_switch.currentMoved(root, context.io)) return err;
        return readImageConfig(context, root, install_switch.previous);
    };
}

fn readInstalledConfig(context: *Context, root: std.Io.Dir) !InstallConfig {
    return readImageConfig(context, root, install_switch.current);
}

fn readImageConfig(context: *Context, root: std.Io.Dir, comptime image: []const u8) !InstallConfig {
    const bytes = try root.readFileAlloc(context.io, image ++ "/" ++ install_config.file_name, context.gpa, .limited(install_config.max_config_bytes));
    const parsed = try install_config.parse(context.gpa, bytes);
    return parsed.value;
}

fn launcherPath(allocator: std.mem.Allocator, root_path: []const u8, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}\\{s}.exe", .{ root_path, name });
}

/// Whether any process runs an executable from the install's image
/// folders (`ownProcesses`).
fn appRunning(context: *Context, root_path: []const u8) !bool {
    return (try ownProcesses(context, root_path)).len > 0;
}

// Move the current image last when setting aside an installation.
const image_folders = [_][]const u8{ install_switch.staged, install_switch.previous, install_switch.parked, install_switch.current };

/// The processes running an executable from an image folder, this
/// one aside (`OwnProcesses`). A process this one may not
/// query is not listed; Restart Manager still reports it while it holds a
/// file.
fn ownProcesses(context: *Context, root_path: []const u8) ![]win.DWORD {
    var found: std.ArrayList(win.DWORD) = .empty;
    const own = try OwnProcesses.init(context, root_path) orelse return found.items;
    var pids: [4096]win.DWORD = undefined;
    var needed: win.DWORD = 0;
    if (win.K32EnumProcesses(&pids, @sizeOf(@TypeOf(pids)), &needed) == 0) return error.ProcessListUnavailable;
    const self = win.GetCurrentProcessId();
    for (pids[0 .. needed / @sizeOf(win.DWORD)]) |pid| {
        if (pid == 0 or pid == self) continue;
        const handle = win.OpenProcess(win.PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) orelse continue;
        defer _ = win.CloseHandle(handle);
        if (own.runs(handle)) try found.append(context.gpa, pid);
    }
    return found.items;
}

/// Which processes run the install's executables. Both sides are compared
/// as Windows resolves them (GetFinalPathNameByHandleW): a process started
/// through a junction, a subst drive or a short name, or an install folder
/// recorded through one, still matches.
const OwnProcesses = struct {
    /// The image folders that exist, resolved, each ending in `\`.
    folders: []const []const u16,
    /// <root>\app\ as given, for an executable that cannot be opened.
    prefix: []const u16,

    /// Null when no image folder exists: nothing can run from one.
    fn init(context: *Context, root_path: []const u8) !?OwnProcesses {
        var folders: std.ArrayList([]const u16) = .empty;
        var path_buffer: [win.MAX_PATH_WIDE]u16 = undefined;
        var final_buffer: [win.MAX_PATH_WIDE]u16 = undefined;
        for (image_folders) |name| {
            const path = try std.fs.path.join(context.gpa, &.{ root_path, name });
            const path_w = extendedPath(&path_buffer, path) orelse continue;
            const final = finalPath(path_w, &final_buffer) orelse continue;
            const folder = try context.gpa.alloc(u16, final.len + 1);
            @memcpy(folder[0..final.len], final);
            folder[final.len] = '\\';
            try folders.append(context.gpa, folder);
        }
        if (folders.items.len == 0) return null;
        const prefix = try std.fmt.allocPrint(context.gpa, "{s}\\{s}\\", .{ root_path, install_switch.current });
        return .{ .folders = folders.items, .prefix = try std.unicode.wtf8ToWtf16LeAlloc(context.gpa, prefix) };
    }

    /// Whether the process `handle` (opened with at least
    /// PROCESS_QUERY_LIMITED_INFORMATION) runs one of them.
    fn runs(own: OwnProcesses, handle: win.HANDLE) bool {
        var image_buffer: [win.MAX_PATH_WIDE]u16 = undefined;
        var final_buffer: [win.MAX_PATH_WIDE]u16 = undefined;
        var image_len: win.DWORD = image_buffer.len - 1;
        if (win.QueryFullProcessImageNameW(handle, 0, &image_buffer, &image_len) == 0) return false;
        image_buffer[image_len] = 0;
        return if (finalPath(image_buffer[0..image_len :0], &final_buffer)) |image|
            startsWithAnyIgnoreCase(image, own.folders)
        else
            startsWithIgnoreCaseWide(image_buffer[0..image_len], own.prefix);
    }
};

/// The normalized NT path (\Device\HarddiskVolume3\...) of the file or
/// folder `path` names, in `buffer`; null when it cannot be opened.
fn finalPath(path: [:0]const u16, buffer: []u16) ?[]const u16 {
    const handle = win.CreateFileW(path.ptr, win.FILE_READ_ATTRIBUTES, win.FILE_SHARE_ALL, null, win.OPEN_EXISTING, win.FILE_FLAG_BACKUP_SEMANTICS, null);
    if (handle == win.INVALID_HANDLE_VALUE) return null;
    defer _ = win.CloseHandle(handle);
    const length = win.GetFinalPathNameByHandleW(handle, buffer.ptr, @intCast(buffer.len), win.FILE_NAME_NORMALIZED_NT);
    if (length == 0 or length >= buffer.len) return null;
    return buffer[0..length];
}

/// `path` as GetFullPathNameW resolves it: absolute, without `.` and `..`
/// or a trailing separator. Unchanged when it cannot be resolved.
fn fullPath(allocator: std.mem.Allocator, path: []const u8) []const u8 {
    const path_w = std.unicode.wtf8ToWtf16LeAllocZ(allocator, path) catch return path;
    const buffer = allocator.alloc(u16, win.MAX_PATH_WIDE) catch return path;
    const length = win.GetFullPathNameW(path_w.ptr, @intCast(buffer.len), buffer.ptr, null);
    if (length == 0 or length >= buffer.len) return path;
    var full = buffer[0..length];
    while (full.len > 3 and full[full.len - 1] == '\\') full = full[0 .. full.len - 1];
    return std.unicode.wtf16LeToWtf8Alloc(allocator, full) catch path;
}

/// `path` as an extended-length path (`\\?\C:\...`, `\\?\UNC\server\...`)
/// in `buffer`, so no file of the image is too deep for MAX_PATH.
fn extendedPath(buffer: []u16, path: []const u8) ?[:0]const u16 {
    const unc = std.mem.startsWith(u8, path, "\\\\") or std.mem.startsWith(u8, path, "//");
    const already = std.mem.startsWith(u8, path, "\\\\?\\");
    const prefix: []const u8 = if (already) "" else if (unc) "\\\\?\\UNC" else "\\\\?\\";
    const rest = if (unc and !already) path[1..] else path;
    if (prefix.len + rest.len + 1 > buffer.len) return null;
    for (prefix, 0..) |byte, index| buffer[index] = byte;
    const length = std.unicode.wtf8ToWtf16Le(buffer[prefix.len..], rest) catch return null;
    const end = prefix.len + length;
    if (end >= buffer.len) return null;
    for (buffer[prefix.len..end]) |*unit| {
        if (unit.* == '/') unit.* = '\\';
    }
    buffer[end] = 0;
    return buffer[0..end :0];
}

fn startsWithAnyIgnoreCase(value: []const u16, prefixes: []const []const u16) bool {
    for (prefixes) |prefix| {
        if (startsWithIgnoreCaseWide(value, prefix)) return true;
    }
    return false;
}

/// Windows' case mapping, as the file system compares names.
fn startsWithIgnoreCaseWide(value: []const u16, prefix: []const u16) bool {
    if (value.len < prefix.len) return false;
    for (value[0..prefix.len], prefix) |a, b| {
        if (std.os.windows.toUpperWtf16(a) != std.os.windows.toUpperWtf16(b)) return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// Closing the app and moving the installed version aside

/// Asks the app's processes to close through Restart Manager, waits up to
/// ten seconds for them, and ends the ones still running. True once none
/// runs.
fn closeOwnProcesses(context: *Context, root_path: []const u8) !bool {
    var pids = try ownProcesses(context, root_path);
    if (pids.len == 0) return true;
    shutDownPolitely(context.gpa, pids);
    var waited: usize = 0;
    while (waited < 40) : (waited += 1) {
        pids = try ownProcesses(context, root_path);
        if (pids.len == 0) return true;
        win.Sleep(250);
    }
    const own = try OwnProcesses.init(context, root_path) orelse return true;
    for (pids) |pid| {
        const handle = win.OpenProcess(win.PROCESS_TERMINATE | win.SYNCHRONIZE | win.PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) orelse continue;
        defer _ = win.CloseHandle(handle);
        // The process may have exited since it was listed, and its id gone
        // to another program: only the app's own executable is ended.
        if (!own.runs(handle)) continue;
        _ = win.TerminateProcess(handle, 1);
        _ = win.WaitForSingleObject(handle, 5_000);
    }
    return (try ownProcesses(context, root_path)).len == 0;
}

/// Restart Manager's polite shutdown of exactly these processes: a window
/// gets WM_QUERYENDSESSION and WM_ENDSESSION, as when Windows updates,
/// and may refuse; a console process gets a close event.
fn shutDownPolitely(allocator: std.mem.Allocator, pids: []const win.DWORD) void {
    var processes: std.ArrayList(win.RM_UNIQUE_PROCESS) = .empty;
    for (pids) |pid| {
        const handle = win.OpenProcess(win.PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) orelse continue;
        defer _ = win.CloseHandle(handle);
        var created: win.FILETIME = .{};
        var unused: [3]win.FILETIME = undefined;
        if (win.GetProcessTimes(handle, &created, &unused[0], &unused[1], &unused[2]) == 0) continue;
        processes.append(allocator, .{ .dwProcessId = pid, .ProcessStartTime = created }) catch return;
    }
    if (processes.items.len == 0) return;
    var session: win.DWORD = 0;
    var key: [win.RM_SESSION_KEY_LEN]u16 = undefined;
    if (win.RmStartSession(&session, 0, &key) != 0) return;
    defer _ = win.RmEndSession(session);
    if (win.RmRegisterResources(session, 0, null, @intCast(processes.items.len), processes.items.ptr, 0, null) != 0) return;
    _ = win.RmShutdown(session, 0, null);
}

fn setAsideEntries(launcher: []const u8, old_launcher: []const u8) [image_folders.len + 2][]const u8 {
    return image_folders ++ [_][]const u8{ launcher, old_launcher };
}

/// `set-aside`: see `Helper`.
fn setAsideInstalled(context: *Context, root_path: []const u8, launcher: []const u8, list_path: []const u8) u8 {
    const old_launcher = std.fmt.allocPrint(context.gpa, "{s}.old", .{launcher}) catch return helper_failed;
    const entries = setAsideEntries(launcher, old_launcher);
    // What an earlier run left there goes first.
    _ = set_aside.clearStaging(context.io, root_path);
    var attempt: usize = 1;
    while (true) : (attempt += 1) {
        const result = set_aside.setAside(context.gpa, context.io, root_path, &entries, win32_mover) catch return helper_failed;
        switch (result) {
            .moved => |staged| {
                _ = set_aside.deleteTree(context.io, staged);
                _ = set_aside.clearStaging(context.io, root_path);
                return helper_no;
            },
            .blocked => |blocked| {
                // What did not go back exists only under .native-old now:
                // no retry, which would clear it first.
                if (!blocked.restored) return helper_failed;
                // A program that holds a file for a moment (a scanner, an
                // indexer) lets go within the retries, as in
                // electron-builder and Inno Setup.
                if (attempt < 5) {
                    win.Sleep(1000);
                } else {
                    writeHolders(context, root_path, &entries, list_path);
                    return helper_yes;
                }
            },
        }
    }
}

const win32_mover: set_aside.Mover = .{ .move = moveWithoutReplacing };

/// MoveFileExW, which needs only delete access to the source: it renames
/// an executable that runs and a file mapped into another process.
fn moveWithoutReplacing(_: ?*anyopaque, from: []const u8, to: []const u8) bool {
    var from_buffer: [win.MAX_PATH_WIDE]u16 = undefined;
    var to_buffer: [win.MAX_PATH_WIDE]u16 = undefined;
    const from_w = extendedPath(&from_buffer, from) orelse return false;
    const to_w = extendedPath(&to_buffer, to) orelse return false;
    return win.MoveFileExW(from_w.ptr, to_w.ptr, 0) != 0;
}

/// Writes the programs Restart Manager finds using any file of `entries`
/// to `list_path`, one per line in UTF-16LE, for the installer's message.
/// Files only: one folder among them fails the whole query. Nothing is
/// written when none is found.
fn writeHolders(context: *Context, root_path: []const u8, entries: []const []const u8, list_path: []const u8) void {
    const names = holderNames(context, root_path, entries) catch return;
    const text = set_aside.formatHolders(context.gpa, names) catch return;
    if (text.len == 0) return;
    const units = std.unicode.wtf8ToWtf16LeAlloc(context.gpa, text) catch return;
    std.Io.Dir.cwd().writeFile(context.io, .{ .sub_path = list_path, .data = std.mem.sliceAsBytes(units) }) catch {};
}

fn holderNames(context: *Context, root_path: []const u8, entries: []const []const u8) ![]const []const u8 {
    var files: std.ArrayList([*:0]const u16) = .empty;
    var buffer: [win.MAX_PATH_WIDE]u16 = undefined;
    var root = try std.Io.Dir.cwd().openDir(context.io, root_path, .{ .iterate = true });
    defer root.close(context.io);
    const kinds = try set_aside.entryKinds(context.gpa, context.io, root, entries);
    for (entries, kinds) |name, found| {
        const kind = found orelse continue;
        if (kind != .directory) {
            const path = extendedPath(&buffer, try std.fs.path.join(context.gpa, &.{ root_path, name })) orelse continue;
            try files.append(context.gpa, (try context.gpa.dupeZ(u16, path)).ptr);
            continue;
        }
        var dir = root.openDir(context.io, name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
        defer dir.close(context.io);
        var walker = try dir.walk(context.gpa);
        defer walker.deinit();
        while (walker.next(context.io) catch null) |entry| {
            if (entry.kind == .directory) continue;
            const path = extendedPath(&buffer, try std.fs.path.join(context.gpa, &.{ root_path, name, entry.path })) orelse continue;
            try files.append(context.gpa, (try context.gpa.dupeZ(u16, path)).ptr);
        }
    }
    var names: std.ArrayList([]const u8) = .empty;
    if (files.items.len == 0) return names.items;

    var session: win.DWORD = 0;
    var key: [win.RM_SESSION_KEY_LEN]u16 = undefined;
    if (win.RmStartSession(&session, 0, &key) != 0) return error.RestartManagerUnavailable;
    defer _ = win.RmEndSession(session);
    if (win.RmRegisterResources(session, @intCast(files.items.len), files.items.ptr, 0, null, 0, null) != 0) return error.RestartManagerUnavailable;
    var infos: []win.RM_PROCESS_INFO = &.{};
    var attempts: usize = 0;
    while (true) : (attempts += 1) {
        var needed: u32 = 0;
        var count: u32 = @intCast(infos.len);
        var reasons: win.DWORD = 0;
        const status = win.RmGetList(session, &needed, &count, if (infos.len > 0) infos.ptr else null, &reasons);
        if (status == 0) {
            infos = infos[0..count];
            break;
        }
        if (status != win.ERROR_MORE_DATA or attempts == 3) return error.RestartManagerUnavailable;
        infos = try context.gpa.alloc(win.RM_PROCESS_INFO, needed + 4);
    }
    for (infos) |info| {
        const units = std.mem.sliceTo(&info.strAppName, 0);
        const app_name = std.mem.trim(u8, try std.unicode.wtf16LeToWtf8Alloc(context.gpa, units), " \t");
        // A console program without a title is named " ".
        const name = if (app_name.len > 0)
            app_name
        else if (imageName(context.gpa, info.Process.dwProcessId)) |image|
            image
        else
            try std.fmt.allocPrint(context.gpa, "Process {d}", .{info.Process.dwProcessId});
        try names.append(context.gpa, name);
    }
    return names.items;
}

/// The file name of the executable process `pid` runs, when it can be
/// queried.
fn imageName(allocator: std.mem.Allocator, pid: win.DWORD) ?[]const u8 {
    const handle = win.OpenProcess(win.PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) orelse return null;
    defer _ = win.CloseHandle(handle);
    var image: [win.MAX_PATH_WIDE]u16 = undefined;
    var length: win.DWORD = image.len;
    if (win.QueryFullProcessImageNameW(handle, 0, &image, &length) == 0) return null;
    const path = std.unicode.wtf16LeToWtf8Alloc(allocator, image[0..length]) catch return null;
    return std.fs.path.basenameWindows(path);
}

/// `clean-up`: see `Helper`.
fn cleanUpAfterUninstall(context: *Context, root_path: []const u8, bundle_id: []const u8, scope: Scope) u8 {
    // Processes the uninstaller just closed may take a moment to let go.
    var attempt: usize = 0;
    while (!set_aside.clearStaging(context.io, root_path) and attempt < 8) : (attempt += 1) win.Sleep(250);
    const dirs = set_aside.leftoverDirectories(context.gpa, context.io, root_path, &image_folders) catch return helper_failed;
    const staging_left = if (std.Io.Dir.cwd().openDir(context.io, root_path, .{})) |root| blk: {
        defer root.close(context.io);
        root.access(context.io, set_aside.staging, .{}) catch break :blk false;
        break :blk true;
    } else |_| false;
    if (!staging_left and dirs.len == 0) return helper_no;
    const scheduled = switch (scope) {
        .user => scheduleAtSignIn(context, root_path, bundle_id, dirs),
        .machine => scheduleAtRestart(context, root_path, dirs),
    };
    return if (scheduled) helper_yes else helper_failed;
}

pub const run_once_key = "Software\\Microsoft\\Windows\\CurrentVersion\\RunOnce";

/// A RunOnce entry of the current user that removes the leftovers at the
/// next sign-in (set_aside.cleanupCommand). An installation for the
/// current user runs unelevated, where neither MoveFileEx's
/// MOVEFILE_DELAY_UNTIL_REBOOT nor NSIS's /REBOOTOK schedules anything.
fn scheduleAtSignIn(context: *Context, root_path: []const u8, bundle_id: []const u8, dirs: []const []const u8) bool {
    var system_buffer: [win.MAX_PATH_WIDE]u16 = undefined;
    const system_len = win.GetSystemDirectoryW(&system_buffer, system_buffer.len);
    if (system_len == 0 or system_len >= system_buffer.len) return false;
    const system_dir = std.unicode.wtf16LeToWtf8Alloc(context.gpa, system_buffer[0..system_len]) catch return false;
    const cmd_exe = std.fs.path.join(context.gpa, &.{ system_dir, "cmd.exe" }) catch return false;
    const command = (set_aside.cleanupCommand(context.gpa, cmd_exe, root_path, dirs) catch return false) orelse return false;
    const name = std.fmt.allocPrint(context.gpa, "{s}.cleanup", .{bundle_id}) catch return false;
    var key: win.HKEY = undefined;
    if (win.RegCreateKeyExW(win.HKEY_CURRENT_USER, std.unicode.utf8ToUtf16LeStringLiteral(run_once_key), 0, null, 0, win.KEY_WRITE, null, &key, null) != win.ERROR_SUCCESS) return false;
    defer _ = win.RegCloseKey(key);
    const data = std.unicode.wtf8ToWtf16LeAllocZ(context.gpa, command) catch return false;
    const bytes = std.mem.sliceAsBytes(data[0 .. data.len + 1]);
    return win.RegSetValueExW(key, wide(context.gpa, name) catch return false, 0, win.REG_SZ, bytes.ptr, @intCast(bytes.len)) == win.ERROR_SUCCESS;
}

/// An elevated uninstaller of an installation for all users schedules the
/// leftovers for deletion at the next restart: every file of
/// `.native-old`, then its folders deepest first, the leftover folders and
/// the install folder, which Windows removes only while empty.
fn scheduleAtRestart(context: *Context, root_path: []const u8, dirs: []const []const u8) bool {
    if (!win.isElevated()) return false;
    var paths: std.ArrayList([]const u8) = .empty;
    var folders: std.ArrayList([]const u8) = .empty;
    const staging_path = std.fs.path.join(context.gpa, &.{ root_path, set_aside.staging }) catch return false;
    if (std.Io.Dir.cwd().openDir(context.io, staging_path, .{ .iterate = true, .follow_symlinks = false })) |dir_value| {
        var dir = dir_value;
        defer dir.close(context.io);
        var walker = dir.walk(context.gpa) catch return false;
        defer walker.deinit();
        while (walker.next(context.io) catch null) |entry| {
            const path = std.fs.path.join(context.gpa, &.{ staging_path, entry.path }) catch return false;
            (if (entry.kind == .directory) &folders else &paths).append(context.gpa, path) catch return false;
        }
        var index = folders.items.len;
        while (index > 0) {
            index -= 1;
            paths.append(context.gpa, folders.items[index]) catch return false;
        }
        paths.append(context.gpa, staging_path) catch return false;
    } else |_| {}
    for (dirs) |dir| paths.append(context.gpa, std.fs.path.join(context.gpa, &.{ root_path, dir }) catch return false) catch return false;
    paths.append(context.gpa, root_path) catch return false;
    var buffer: [win.MAX_PATH_WIDE]u16 = undefined;
    for (paths.items) |path| {
        const path_w = extendedPath(&buffer, path) orelse return false;
        if (win.MoveFileExW(path_w.ptr, null, win.MOVEFILE_DELAY_UNTIL_REBOOT) == 0) return false;
    }
    return true;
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
    @setEvalBranchQuota(10_000);
    const prefix = std.unicode.utf8ToUtf16LeStringLiteral("C:\\Users\\Me\\AppData\\Local\\Programs\\Demo\\app\\");
    try std.testing.expect(startsWithIgnoreCaseWide(std.unicode.utf8ToUtf16LeStringLiteral("c:\\users\\me\\appdata\\local\\programs\\demo\\APP\\bin\\demo.exe"), prefix));
    try std.testing.expect(!startsWithIgnoreCaseWide(std.unicode.utf8ToUtf16LeStringLiteral("C:\\Users\\Me\\AppData\\Local\\Programs\\Demo\\app.prev\\bin\\demo.exe"), prefix));
    // Beyond ASCII too, as NTFS compares names.
    const accented = std.unicode.utf8ToUtf16LeStringLiteral("\\Device\\HarddiskVolume3\\Users\\Zhāng\\app\\");
    try std.testing.expect(startsWithIgnoreCaseWide(std.unicode.utf8ToUtf16LeStringLiteral("\\DEVICE\\HARDDISKVOLUME3\\USERS\\ZHĀNG\\APP\\bin\\demo.exe"), accented));
    const folders = [_][]const u16{ std.unicode.utf8ToUtf16LeStringLiteral("\\Device\\HarddiskVolume3\\Demo\\app.next\\"), prefix };
    try std.testing.expect(startsWithAnyIgnoreCase(std.unicode.utf8ToUtf16LeStringLiteral("\\device\\harddiskvolume3\\demo\\app.next\\bin\\demo.exe"), &folders));
    try std.testing.expect(!startsWithAnyIgnoreCase(std.unicode.utf8ToUtf16LeStringLiteral("\\Device\\HarddiskVolume3\\Demo\\app.nextx\\demo.exe"), &folders));
}

test "paths handed to Win32 are extended-length, with backslashes" {
    var buffer: [128]u16 = undefined;
    const cases = [_][2][]const u8{
        .{ "C:\\Users\\Me\\Acme Notes\\app", "\\\\?\\C:\\Users\\Me\\Acme Notes\\app" },
        .{ "C:/Users/Me/app", "\\\\?\\C:\\Users\\Me\\app" },
        .{ "\\\\server\\share\\Acme\\app", "\\\\?\\UNC\\server\\share\\Acme\\app" },
        .{ "\\\\?\\D:\\Apps\\中文", "\\\\?\\D:\\Apps\\中文" },
    };
    for (cases) |case| {
        const expected = try std.unicode.utf8ToUtf16LeAlloc(std.testing.allocator, case[1]);
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualSlices(u16, expected, extendedPath(&buffer, case[0]).?);
    }
    var small: [8]u16 = undefined;
    try std.testing.expect(extendedPath(&small, "C:\\a\\b") == null);
}

test "helper roots are resolved before the moves take them literally" {
    if (comptime builtin.os.tag == .windows) {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try std.testing.expectEqualStrings("C:\\Apps\\Notes\\bin", fullPath(arena, "C:\\Apps\\.\\Acme\\..\\Notes\\\\bin\\"));
        try std.testing.expectEqualStrings("C:\\Apps\\Notes", fullPath(arena, "C:/Apps/Notes/"));
        try std.testing.expectEqualStrings("D:\\", fullPath(arena, "D:\\"));
    } else return error.SkipZigTest;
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

    try std.testing.expectEqualStrings("C:\\A", parseHelper(&.{ "close", "C:\\A" }).?.close);
    try std.testing.expect(parseHelper(&.{ "close", "A" }) == null);
    const set = parseHelper(&.{ "set-aside", "C:\\Apps\\Acme Notes", "notes.exe", "C:\\Temp\\nsis\\native-in-use.txt" }).?.set_aside;
    try std.testing.expectEqualStrings("C:\\Apps\\Acme Notes", set.root);
    try std.testing.expectEqualStrings("notes.exe", set.launcher);
    try std.testing.expectEqualStrings("C:\\Temp\\nsis\\native-in-use.txt", set.list);
    // The launcher is a name in the root, never a path out of it.
    for ([_][]const u8{ "..\\notes.exe", "bin/notes.exe", "C:notes.exe", ".", ".." }) |launcher| {
        try std.testing.expect(parseHelper(&.{ "set-aside", "C:\\A", launcher, "C:\\list.txt" }) == null);
    }
    try std.testing.expect(parseHelper(&.{ "set-aside", "C:\\A", "notes.exe", "list.txt" }) == null);
    const clean = parseHelper(&.{ "clean-up", "C:\\Program Files\\Acme", "dev.example.notes", "machine" }).?.clean_up;
    try std.testing.expectEqual(Scope.machine, clean.scope);
    try std.testing.expectEqualStrings("dev.example.notes", clean.bundle_id);
    try std.testing.expectEqual(Scope.user, parseHelper(&.{ "clean-up", "C:\\A", "id", "user" }).?.clean_up.scope);
    try std.testing.expect(parseHelper(&.{ "clean-up", "C:\\A", "id", "everyone" }) == null);
    try std.testing.expect(parseHelper(&.{ "clean-up", "C:\\A", "id" }) == null);
}

// Substitute only Win32 operations. The launcher still parses the arguments,
// checks the installation and runs the real signed installer on disk.
fn TestElevatedHost(comptime state: enum { unelevated, unregistered, running, ready }) type {
    return struct {
        const target = "windows-x86_64";

        fn isElevated() bool {
            return state != .unelevated;
        }

        fn isMachineInstall(bundle_id: []const u8, root_path: []const u8) bool {
            return state != .unregistered and std.mem.eql(u8, bundle_id, "dev.example.notes") and
                std.mem.eql(u8, std.fs.path.basename(root_path), "root");
        }

        fn acquire(_: *Context, _: win.DWORD, _: []const u8, _: []const u8) ?@This() {
            return if (state == .running) null else .{};
        }

        fn release(_: @This()) void {}
        fn refresh(_: *Context, _: std.Io.Dir, _: []const u8, _: []const u8) void {}
    };
}

test "a backup alone or an invalid current config cannot supply the install identity" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var context: Context = .{ .gpa = arena.allocator(), .io = io, .silent = true, .title = "test" };

    try tmp.dir.createDirPath(io, install_switch.previous);
    try tmp.dir.writeFile(io, .{ .sub_path = install_switch.previous ++ "/" ++ install_config.file_name, .data = notes_config });
    try std.testing.expectError(error.FileNotFound, readSwitchConfig(&context, tmp.dir));

    try tmp.dir.writeFile(io, .{ .sub_path = install_switch.journal, .data = "switching\n" });
    try tmp.dir.createDirPath(io, install_switch.current);
    try tmp.dir.writeFile(io, .{ .sub_path = install_switch.current ++ "/" ++ install_config.file_name, .data = "{}" });
    try std.testing.expectError(error.InvalidInstallConfig, readSwitchConfig(&context, tmp.dir));
}

test "the elevated launcher checks permissions and process exit before recovering a moved installation" {
    const io = std.testing.io;
    var install = try elevated_apply.testInterruptedInstall();
    defer install.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var context: Context = .{ .gpa = arena.allocator(), .io = io, .silent = true, .title = "test" };
    const root = try install.root.realPathFileAlloc(io, ".", context.gpa);
    const launcher = try std.fs.path.join(context.gpa, &.{ root, "notes.exe" });
    const staging = try install.staging.realPathFileAlloc(io, ".", context.gpa);
    const args = &[_][]const u8{ "42", staging };

    try std.testing.expectError(error.NotElevated, applyElevated(&context, launcher, args, TestElevatedHost(.unelevated)));
    try std.testing.expectError(error.NotInstalledForAllUsers, applyElevated(&context, launcher, args, TestElevatedHost(.unregistered)));
    try std.testing.expectEqual(exit_app_running, try applyElevated(&context, launcher, args, TestElevatedHost(.running)));
    try std.testing.expectError(error.FileNotFound, install.root.access(io, install_switch.current, .{}));
    try install.root.access(io, install_switch.journal, .{});
    try install.root.access(io, install_switch.previous ++ "/" ++ install_config.file_name, .{});

    try std.testing.expectEqual(exit_ok, try applyElevated(&context, launcher, args, TestElevatedHost(.ready)));
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("1.1.0", try install.installedVersion(&buffer));
    try std.testing.expectEqualStrings("updated 1.0.0 1.1.0\n", try install.root.readFile(io, install_switch.update_result, &buffer));
    try std.testing.expectError(error.FileNotFound, install.root.access(io, install_switch.journal, .{}));
}

fn writeTestImage(root: std.Io.Dir, comptime image: []const u8, comptime version: []const u8) !void {
    const config = try std.mem.replaceOwned(u8, std.testing.allocator, notes_config, "1.2.3", version);
    defer std.testing.allocator.free(config);
    try root.createDirPath(std.testing.io, image);
    try root.writeFile(std.testing.io, .{ .sub_path = image ++ "/" ++ install_config.file_name, .data = config });
}

fn denyPromotion(root: std.Io.Dir, io: std.Io, from: [:0]const u8, to: [:0]const u8) !void {
    if (std.mem.eql(u8, from, install_switch.staged)) return error.AccessDenied;
    return install_switch.renameDirectory(root, io, from, to);
}

fn denyPromotionAndBackup(root: std.Io.Dir, io: std.Io, from: [:0]const u8, to: [:0]const u8) !void {
    if (std.mem.eql(u8, from, install_switch.parked)) return error.AccessDenied;
    return denyPromotion(root, io, from, to);
}

fn expectRecoveryRecord(comptime rename: anytype, expected: []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var context: Context = .{ .gpa = arena.allocator(), .io = io, .silent = true, .title = "test" };
    try writeTestImage(tmp.dir, install_switch.parked, "0.9.0");
    try writeTestImage(tmp.dir, install_switch.previous, "1.0.0");
    try writeTestImage(tmp.dir, install_switch.staged, "1.2.3");
    try install_switch.markStaged(tmp.dir, io);
    try tmp.dir.writeFile(io, .{ .sub_path = install_switch.journal, .data = "switching\n" });
    const before = (try readSwitchConfig(&context, tmp.dir)).version;
    const result = install_switch.applyStagedWith(tmp.dir, io, rename);
    recordSwitch(&context, tmp.dir, before, result);
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings(expected, try tmp.dir.readFile(io, install_switch.update_result, &buffer));
}

test "recovery reports the version from app.prev when the switch is busy" {
    try expectRecoveryRecord(denyPromotion, "failed 1.0.0 1.2.3\n");
}

test "the launcher records failure when app is restored but its backup cannot move back" {
    try expectRecoveryRecord(denyPromotionAndBackup, "failed 1.0.0 1.2.3\n");
}

test "the launcher records failure when neither the current image nor its backup can move" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var context: Context = .{ .gpa = arena.allocator(), .io = io, .silent = true, .title = "test" };
    try writeTestImage(tmp.dir, install_switch.previous, "0.9.0");
    try writeTestImage(tmp.dir, install_switch.current, "1.0.0");
    try writeTestImage(tmp.dir, install_switch.staged, "1.2.3");
    try install_switch.markStaged(tmp.dir, io);
    const blocked = struct {
        fn move(root: std.Io.Dir, clock: std.Io, from: [:0]const u8, to: [:0]const u8) !void {
            if (std.mem.eql(u8, to, install_switch.previous)) return error.AccessDenied;
            return install_switch.renameDirectory(root, clock, from, to);
        }
    };
    const before = (try readSwitchConfig(&context, tmp.dir)).version;
    const result = install_switch.applyStagedWith(tmp.dir, io, blocked.move);
    try std.testing.expectError(error.AccessDenied, result);
    recordSwitch(&context, tmp.dir, before, result);
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("failed 1.0.0 1.2.3\n", try tmp.dir.readFile(io, install_switch.update_result, &buffer));
}

test "a fresh switch reports the update once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var context: Context = .{ .gpa = arena.allocator(), .io = io, .silent = true, .title = "test" };
    try writeTestImage(tmp.dir, install_switch.current, "1.0.0");
    try writeTestImage(tmp.dir, install_switch.staged, "1.2.3");
    try install_switch.markStaged(tmp.dir, io);
    const before = (try readSwitchConfig(&context, tmp.dir)).version;
    recordSwitch(&context, tmp.dir, before, install_switch.applyStaged(tmp.dir, io));
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("updated 1.0.0 1.2.3\n", try tmp.dir.readFile(io, install_switch.update_result, &buffer));
    try tmp.dir.deleteFile(io, install_switch.update_result);
    recordSwitch(&context, tmp.dir, "1.2.3", install_switch.applyStaged(tmp.dir, io));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, install_switch.update_result, .{}));
}

test "finishing an interrupted promotion does not report an update" {
    try expectSilentRecovery(.between_renames);
}

test "cleanup after promotion does not report an update with or without the marker" {
    try expectSilentRecovery(.promoted);
    try expectSilentRecovery(.marker_removed);
}

fn expectSilentRecovery(point: enum { between_renames, promoted, marker_removed }) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var context: Context = .{ .gpa = arena.allocator(), .io = io, .silent = true, .title = "test" };

    try writeTestImage(tmp.dir, install_switch.current, "1.0.0");
    try writeTestImage(tmp.dir, install_switch.staged, "1.2.3");
    try writeTestImage(tmp.dir, install_switch.parked, "0.9.0");
    try install_switch.markStaged(tmp.dir, io);
    try tmp.dir.writeFile(io, .{ .sub_path = install_switch.journal, .data = "switching\n" });
    try install_switch.renameDirectory(tmp.dir, io, install_switch.current, install_switch.previous);
    if (point != .between_renames) try install_switch.renameDirectory(tmp.dir, io, install_switch.staged, install_switch.current);
    if (point == .marker_removed) try tmp.dir.deleteFile(io, install_switch.current ++ "/" ++ install_switch.staged_marker);

    const before = (try readSwitchConfig(&context, tmp.dir)).version;
    recordSwitch(&context, tmp.dir, before, install_switch.applyStaged(tmp.dir, io));
    try std.testing.expectEqualStrings("1.2.3", (try readInstalledConfig(&context, tmp.dir)).version);
    try std.testing.expectEqualStrings("1.0.0", (try readImageConfig(&context, tmp.dir, install_switch.previous)).version);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, install_switch.parked, .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, install_switch.journal, .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, install_switch.current ++ "/" ++ install_switch.staged_marker, .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, install_switch.update_result, .{}));
}

test "an unwritable result is not saved for a later launch" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var context: Context = .{ .gpa = arena.allocator(), .io = io, .silent = true, .title = "test" };
    try writeTestImage(tmp.dir, install_switch.current, "1.0.0");
    try writeTestImage(tmp.dir, install_switch.staged, "1.2.3");
    try install_switch.markStaged(tmp.dir, io);
    try tmp.dir.createDirPath(io, install_switch.update_result);
    recordSwitch(&context, tmp.dir, "1.0.0", install_switch.applyStaged(tmp.dir, io));
    try std.testing.expectEqualStrings("1.2.3", (try readInstalledConfig(&context, tmp.dir)).version);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, install_switch.journal, .{}));
    try tmp.dir.deleteDir(io, install_switch.update_result);
    recordSwitch(&context, tmp.dir, "1.2.3", install_switch.applyStaged(tmp.dir, io));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, install_switch.update_result, .{}));
    try std.testing.expect(!install_switch.hasPending(tmp.dir, io));
}

test "an incomplete next release leaves the installed version in place without replaying an old journal" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var context: Context = .{ .gpa = arena.allocator(), .io = io, .silent = true, .title = "test" };
    // A previous launcher could leave the result in the journal when
    // publication failed. Unpacking 1.3.0 then stopped before markStaged.
    try writeTestImage(tmp.dir, install_switch.previous, "1.0.0");
    try writeTestImage(tmp.dir, install_switch.current, "1.2.3");
    try tmp.dir.writeFile(io, .{ .sub_path = install_switch.journal, .data = "updated 1.0.0 1.2.3\n" });
    try writeTestImage(tmp.dir, install_switch.staged, "1.3.0");
    recordSwitch(&context, tmp.dir, "1.2.3", install_switch.applyStaged(tmp.dir, io));
    try std.testing.expectEqualStrings("1.2.3", (try readInstalledConfig(&context, tmp.dir)).version);
    try std.testing.expectEqualStrings("1.3.0", (try readImageConfig(&context, tmp.dir, install_switch.staged)).version);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, install_switch.update_result, .{}));
    try std.testing.expect(!install_switch.hasPending(tmp.dir, io));
}

test "discarding after a failed rollback cleanup does not report success" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var context: Context = .{ .gpa = arena.allocator(), .io = io, .silent = true, .title = "test" };

    try writeTestImage(tmp.dir, install_switch.current, "1.2.3");
    try writeTestImage(tmp.dir, install_switch.previous, "1.0.0");
    try writeTestImage(tmp.dir, install_switch.staged, "1.3.0");
    try install_switch.markStaged(tmp.dir, io);
    const BlockedDelete = struct {
        fn delete(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8) std.Io.Dir.DeleteFileError!void {
            if (std.mem.eql(u8, path, install_switch.journal)) return error.AccessDenied;
            return std.testing.io.vtable.dirDeleteFile(userdata, dir, path);
        }
    };
    var table = io.vtable.*;
    table.dirDeleteFile = BlockedDelete.delete;
    const blocked_io: std.Io = .{ .userdata = io.userdata, .vtable = &table };
    const outcome = install_switch.applyStagedWith(tmp.dir, blocked_io, denyPromotion);
    try std.testing.expectError(error.AccessDenied, outcome);
    try tmp.dir.access(io, install_switch.journal, .{});
    try std.testing.expectEqualStrings("1.0.0", (try readImageConfig(&context, tmp.dir, install_switch.previous)).version);
    recordSwitch(&context, tmp.dir, "1.2.3", outcome);
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("failed 1.2.3 1.3.0\n", try tmp.dir.readFile(io, install_switch.update_result, &buffer));
    try tmp.dir.deleteFile(io, install_switch.update_result);

    // This is the per-user updater's discard operation.
    try install_switch.clearStaged(tmp.dir, io);
    recordSwitch(&context, tmp.dir, "1.2.3", install_switch.applyStaged(tmp.dir, io));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, install_switch.update_result, .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, install_switch.journal, .{}));
    try std.testing.expectEqualStrings("1.2.3", (try readInstalledConfig(&context, tmp.dir)).version);
}

test "an unknown installed version never produces a partial failure record" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var context: Context = .{ .gpa = arena.allocator(), .io = io, .silent = true, .title = "test" };
    try writeTestImage(tmp.dir, install_switch.staged, "1.2.3");
    try install_switch.markStaged(tmp.dir, io);
    recordSwitch(&context, tmp.dir, "", .busy);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, install_switch.update_result, .{}));
}

test "the launcher records a busy switch with the staged target version" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var context: Context = .{ .gpa = arena.allocator(), .io = io, .silent = true, .title = "test" };
    try tmp.dir.createDirPath(io, install_switch.staged);
    try tmp.dir.writeFile(io, .{ .sub_path = install_switch.staged ++ "/" ++ install_config.file_name, .data = notes_config });
    recordSwitch(&context, tmp.dir, "1.0.0", .nothing_staged);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, install_switch.update_result, .{}));
    recordSwitch(&context, tmp.dir, "1.0.0", .busy);
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("failed 1.0.0 1.2.3\n", try tmp.dir.readFile(io, install_switch.update_result, &buffer));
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
    for (image_folders) |name| {
        try tmp.dir.symLink(io, "target", name, .{ .is_directory = true });
        try expectNotesOwner(tmp.dir, .other_app);
        try tmp.dir.deleteFile(io, name);
    }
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
    for ([_][]const u8{ install_switch.staged, install_switch.previous, install_switch.parked }) |name| {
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

test "a configured app cannot override a foreign parked backup" {
    try expectForeignImageRejected(install_switch.parked, .configured);
}

test "uninstall moves a parked backup aside and removes leftover directories" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    const dir = "root/" ++ install_switch.parked;
    try tmp.dir.createDirPath(io, dir ++ "/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = dir ++ "/bin/notes.exe", .data = "old" });
    const root = try tmp.dir.realPathFileAlloc(io, "root", arena.allocator());
    const entries = setAsideEntries("notes.exe", "notes.exe.old");
    var mover: set_aside.TestMover = .{ .io = io };
    const result = try set_aside.setAside(arena.allocator(), io, root, &entries, mover.mover());
    try std.testing.expect(set_aside.deleteTree(io, result.moved));
    try std.testing.expect(set_aside.clearStaging(io, root));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, dir, .{}));
    try tmp.dir.createDirPath(io, dir ++ "/bin/empty");
    const left = try set_aside.leftoverDirectories(arena.allocator(), io, root, &image_folders);
    try std.testing.expectEqual(0, left.len);
    try tmp.dir.deleteDir(io, "root");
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
