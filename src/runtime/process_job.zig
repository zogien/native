//! Windows process-tree ownership for the children the runtime spawns.
//!
//! Terminating a Windows process does not reach its descendants, so each
//! child the runtime owns (a `Cmd.spawn` effect, the service host's
//! child) runs in its own Job Object. The child is created suspended,
//! assigned to a fresh job, and only then resumed: ownership exists before
//! the child runs any code of its own, and every process it starts lands
//! in the same job. Stopping the child terminates the job, the whole tree
//! at once. `KILL_ON_JOB_CLOSE` makes the system end the tree when the
//! last job handle closes, so a host that dies while it still owns the
//! tree takes the tree with it. `BREAKAWAY_OK` lets a descendant leave on
//! purpose with `CREATE_BREAKAWAY_FROM_JOB`; silent breakaway is not
//! allowed, so ordinary descendants stay owned.
//!
//! A child that finishes normally releases its job instead of killing it:
//! any survivor no longer holds the effect's pipes and lives on, as the
//! survivors of a completed process group do on POSIX.
//!
//! The suspended start leaves one narrow window: a host killed between
//! `CreateProcess` and the assignment leaves the never-resumed child
//! suspended. Creating the child inside the job instead
//! (`PROC_THREAD_ATTRIBUTE_JOB_LIST`) needs a hand-written
//! `CreateProcessW`, which would replace std.process.spawn's executable
//! search, argument quoting and pipe setup.

const std = @import("std");
const builtin = @import("builtin");

pub const supported = builtin.os.tag == .windows;

pub const Error = error{ProcessJobUnavailable};

/// One child's job. Copyable; exactly one of `terminate`+`close`,
/// `release`, or `close` ends it.
pub const Job = if (supported) struct {
    handle: win.HANDLE,

    /// Takes ownership of `child`, which must have been spawned with
    /// `start_suspended`: assigns it to a new job, then resumes it. On
    /// error the child has run none of its own code, and the caller
    /// kills it.
    pub fn adopt(child: *const std.process.Child) Error!Job {
        const process = child.id orelse return error.ProcessJobUnavailable;
        const handle = win.CreateJobObjectW(null, null) orelse return error.ProcessJobUnavailable;
        // Closing the job on any later error ends an assigned child
        // through KILL_ON_JOB_CLOSE before it was ever resumed.
        errdefer _ = win.CloseHandle(handle);
        if (!setLimitFlags(handle, win.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | win.JOB_OBJECT_LIMIT_BREAKAWAY_OK)) return error.ProcessJobUnavailable;
        if (win.AssignProcessToJobObject(handle, process) == 0) return error.ProcessJobUnavailable;
        if (std.os.windows.ntdll.NtResumeThread(child.thread_handle, null) != .SUCCESS) return error.ProcessJobUnavailable;
        return .{ .handle = handle };
    }

    /// Ends every process still in the job. The handle stays open.
    pub fn terminate(self: Job) void {
        _ = win.TerminateJobObject(self.handle, 1);
    }

    /// Gives up ownership without ending the processes still in the job.
    /// If the kill-on-close limit cannot be lifted, closing the handle
    /// ends them instead.
    pub fn release(self: Job) void {
        _ = setLimitFlags(self.handle, win.JOB_OBJECT_LIMIT_BREAKAWAY_OK);
        _ = win.CloseHandle(self.handle);
    }

    /// Closes the handle. With the kill-on-close limit in place this ends
    /// every process still in the job, exactly what a dying host gets.
    pub fn close(self: Job) void {
        _ = win.CloseHandle(self.handle);
    }

    fn setLimitFlags(handle: win.HANDLE, flags: win.DWORD) bool {
        var limits = std.mem.zeroes(win.JOBOBJECT_EXTENDED_LIMIT_INFORMATION);
        limits.BasicLimitInformation.LimitFlags = flags;
        return win.SetInformationJobObject(handle, win.JobObjectExtendedLimitInformation, &limits, @sizeOf(win.JOBOBJECT_EXTENDED_LIMIT_INFORMATION)) != 0;
    }
} else void;

const win = if (supported) struct {
    const HANDLE = std.os.windows.HANDLE;
    const DWORD = u32;
    const BOOL = i32;

    const JobObjectExtendedLimitInformation: c_int = 9;
    const JOB_OBJECT_LIMIT_BREAKAWAY_OK: DWORD = 0x0000_0800;
    const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: DWORD = 0x0000_2000;

    const JOBOBJECT_BASIC_LIMIT_INFORMATION = extern struct {
        PerProcessUserTimeLimit: i64,
        PerJobUserTimeLimit: i64,
        LimitFlags: DWORD,
        MinimumWorkingSetSize: usize,
        MaximumWorkingSetSize: usize,
        ActiveProcessLimit: DWORD,
        Affinity: usize,
        PriorityClass: DWORD,
        SchedulingClass: DWORD,
    };
    const IO_COUNTERS = extern struct {
        ReadOperationCount: u64,
        WriteOperationCount: u64,
        OtherOperationCount: u64,
        ReadTransferCount: u64,
        WriteTransferCount: u64,
        OtherTransferCount: u64,
    };
    const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = extern struct {
        BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION,
        IoInfo: IO_COUNTERS,
        ProcessMemoryLimit: usize,
        JobMemoryLimit: usize,
        PeakProcessMemoryUsed: usize,
        PeakJobMemoryUsed: usize,
    };

    extern "kernel32" fn CreateJobObjectW(lpJobAttributes: ?*anyopaque, lpName: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn SetInformationJobObject(hJob: HANDLE, JobObjectInformationClass: c_int, lpJobObjectInformation: *const anyopaque, cbJobObjectInformationLength: DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn AssignProcessToJobObject(hJob: HANDLE, hProcess: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn TerminateJobObject(hJob: HANDLE, uExitCode: u32) callconv(.winapi) BOOL;
    extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;
} else struct {};

const testing = std.testing;

const test_win = if (supported) struct {
    const SYNCHRONIZE: u32 = 0x0010_0000;
    const PROCESS_TERMINATE: u32 = 0x0001;
    const WAIT_OBJECT_0: u32 = 0;
    extern "kernel32" fn OpenProcess(dwDesiredAccess: u32, bInheritHandle: i32, dwProcessId: u32) callconv(.winapi) ?std.os.windows.HANDLE;
    extern "kernel32" fn WaitForSingleObject(hHandle: std.os.windows.HANDLE, dwMilliseconds: u32) callconv(.winapi) u32;
    extern "kernel32" fn TerminateProcess(hProcess: std.os.windows.HANDLE, uExitCode: u32) callconv(.winapi) i32;
} else struct {};

/// Whether the held process is gone within `timeout_ms`. Tests hold
/// grandchildren by handle from the moment their pid is read, so the pid
/// cannot be reused under the wait or the cleanup kill.
fn exitsWithin(process: win.HANDLE, timeout_ms: u32) bool {
    return test_win.WaitForSingleObject(process, timeout_ms) == test_win.WAIT_OBJECT_0;
}

/// Ends the held process if it still runs, then drops the handle.
fn releaseHeld(process: win.HANDLE) void {
    _ = test_win.TerminateProcess(process, 1);
    _ = win.CloseHandle(process);
}

/// #39's launcher shape: cmd starts a PowerShell grandchild that inherits
/// stdout and prints its pid, then cmd exits at once.
const launcher_script = "@echo off\r\nstart \"\" /b powershell.exe -NoLogo -NoProfile -NonInteractive -Command \"$PID; Start-Sleep 60\"\r\n";

const Tree = struct {
    child: std.process.Child,
    job: Job,
    grandchild: win.HANDLE,

    fn start(io: std.Io, launcher: []const u8) !Tree {
        var child = try std.process.spawn(io, .{
            .argv = &.{ "cmd.exe", "/c", launcher },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
            .create_no_window = true,
            .start_suspended = true,
        });
        errdefer child.kill(io);
        const job = try Job.adopt(&child);
        errdefer job.close();
        var line: [32]u8 = undefined;
        var len: usize = 0;
        while (std.mem.indexOfScalar(u8, line[0..len], '\n') == null) {
            if (len == line.len) return error.TestUnexpectedResult;
            const slices: [1][]u8 = .{line[len..]};
            const count = try child.stdout.?.readStreaming(io, &slices);
            if (count == 0) return error.TestUnexpectedResult;
            len += count;
        }
        const text = std.mem.trim(u8, line[0..std.mem.indexOfScalar(u8, line[0..len], '\n').?], " \r");
        const pid = try std.fmt.parseInt(u32, text, 10);
        const grandchild = test_win.OpenProcess(test_win.SYNCHRONIZE | test_win.PROCESS_TERMINATE, 0, pid) orelse return error.TestUnexpectedResult;
        return .{ .child = child, .job = job, .grandchild = grandchild };
    }

    /// Reaps the direct child (cmd, long gone) and closes its handles.
    fn reap(self: *Tree, io: std.Io) void {
        _ = self.child.wait(io) catch {};
    }
};

fn writeLauncher(io: std.Io, tmp: *testing.TmpDir, buffer: []u8) ![]const u8 {
    try tmp.dir.writeFile(io, .{ .sub_path = "held.cmd", .data = launcher_script });
    return std.fmt.bufPrint(buffer, ".zig-cache\\tmp\\{s}\\held.cmd", .{tmp.sub_path[0..]});
}

test "terminating a job ends the grandchild a launcher left holding stdout" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var tree = try Tree.start(io, try writeLauncher(io, &tmp, &path_buffer));
    defer tree.reap(io);
    defer releaseHeld(tree.grandchild);
    defer tree.job.close();

    tree.job.terminate();
    try testing.expect(exitsWithin(tree.grandchild, 5_000));
    // The last write end died with the tree, so the pipe reads EOF.
    var buffer: [64]u8 = undefined;
    const slices: [1][]u8 = .{&buffer};
    const count = tree.child.stdout.?.readStreaming(io, &slices) catch 0;
    try testing.expectEqual(@as(usize, 0), count);
}

test "closing a job's last handle ends its tree, as a dying host does" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var tree = try Tree.start(io, try writeLauncher(io, &tmp, &path_buffer));
    defer tree.reap(io);
    defer releaseHeld(tree.grandchild);

    tree.job.close();
    try testing.expect(exitsWithin(tree.grandchild, 5_000));
}

test "releasing a job leaves the processes still in it running" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var tree = try Tree.start(io, try writeLauncher(io, &tmp, &path_buffer));
    defer tree.reap(io);
    defer releaseHeld(tree.grandchild);

    tree.job.release();
    try testing.expect(!exitsWithin(tree.grandchild, 500));
}

test "each job owns only its own tree" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    const launcher = try writeLauncher(io, &tmp, &path_buffer);
    var first = try Tree.start(io, launcher);
    defer first.reap(io);
    defer releaseHeld(first.grandchild);
    defer first.job.close();
    var second = try Tree.start(io, launcher);
    defer second.reap(io);
    defer releaseHeld(second.grandchild);
    defer second.job.close();

    first.job.terminate();
    try testing.expect(exitsWithin(first.grandchild, 5_000));
    try testing.expect(!exitsWithin(second.grandchild, 500));
}

comptime {
    if (supported and @sizeOf(usize) == 8) {
        // Layout pins against the Windows SDK's x64 definitions.
        std.debug.assert(@sizeOf(win.JOBOBJECT_BASIC_LIMIT_INFORMATION) == 64);
        std.debug.assert(@sizeOf(win.JOBOBJECT_EXTENDED_LIMIT_INFORMATION) == 144);
    }
}
