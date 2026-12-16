//! The Win32 surface the launcher, installer helper and uninstaller use,
//! declared here so the program links nothing beyond the system DLLs.

const std = @import("std");

pub const HANDLE = std.os.windows.HANDLE;
pub const HKEY = *opaque {};
pub const HWND = *opaque {};
pub const DWORD = u32;
pub const BOOL = i32;
pub const HRESULT = i32;
pub const WCHAR = u16;

pub const GUID = extern struct {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [8]u8,

    pub fn parse(comptime text: []const u8) GUID {
        @setEvalBranchQuota(10_000);
        var guid: GUID = undefined;
        guid.data1 = std.fmt.parseInt(u32, text[0..8], 16) catch unreachable;
        guid.data2 = std.fmt.parseInt(u16, text[9..13], 16) catch unreachable;
        guid.data3 = std.fmt.parseInt(u16, text[14..18], 16) catch unreachable;
        guid.data4[0] = std.fmt.parseInt(u8, text[19..21], 16) catch unreachable;
        guid.data4[1] = std.fmt.parseInt(u8, text[21..23], 16) catch unreachable;
        for (0..6) |index| {
            guid.data4[2 + index] = std.fmt.parseInt(u8, text[24 + 2 * index ..][0..2], 16) catch unreachable;
        }
        return guid;
    }
};

pub const STARTUPINFOW = extern struct {
    cb: DWORD = @sizeOf(STARTUPINFOW),
    lpReserved: ?[*:0]u16 = null,
    lpDesktop: ?[*:0]u16 = null,
    lpTitle: ?[*:0]u16 = null,
    dwX: DWORD = 0,
    dwY: DWORD = 0,
    dwXSize: DWORD = 0,
    dwYSize: DWORD = 0,
    dwXCountChars: DWORD = 0,
    dwYCountChars: DWORD = 0,
    dwFillAttribute: DWORD = 0,
    dwFlags: DWORD = 0,
    wShowWindow: u16 = 0,
    cbReserved2: u16 = 0,
    lpReserved2: ?*u8 = null,
    hStdInput: ?HANDLE = null,
    hStdOutput: ?HANDLE = null,
    hStdError: ?HANDLE = null,
};

pub const PROCESS_INFORMATION = extern struct {
    hProcess: HANDLE,
    hThread: HANDLE,
    dwProcessId: DWORD,
    dwThreadId: DWORD,
};

pub const PROPERTYKEY = extern struct {
    fmtid: GUID,
    pid: DWORD,
};

/// PROPVARIANT, 16 bytes on 32-bit and 24 bytes on 64-bit Windows; only
/// the VT_LPWSTR form is used here.
pub const PROPVARIANT = extern struct {
    vt: u16,
    reserved1: u16 = 0,
    reserved2: u16 = 0,
    reserved3: u16 = 0,
    value: [2]usize = .{ 0, 0 },
};

/// The longest path the wide-character file APIs accept.
pub const MAX_PATH_WIDE: usize = 32768;

pub const HKEY_CURRENT_USER: HKEY = @ptrFromInt(0x80000001);
pub const HKEY_LOCAL_MACHINE: HKEY = @ptrFromInt(0x80000002);
pub const KEY_READ: DWORD = 0x20019;
pub const KEY_WRITE: DWORD = 0x20006;
pub const REG_SZ: DWORD = 1;
pub const REG_DWORD: DWORD = 4;
pub const ERROR_SUCCESS: i32 = 0;
pub const ERROR_FILE_NOT_FOUND: i32 = 2;
/// The user declined the UAC prompt.
pub const ERROR_CANCELLED: DWORD = 1223;

pub const PROCESS_QUERY_LIMITED_INFORMATION: DWORD = 0x1000;
pub const SYNCHRONIZE: DWORD = 0x0010_0000;
pub const WAIT_OBJECT_0: DWORD = 0;
pub const WAIT_ABANDONED: DWORD = 0x80;
pub const INFINITE: DWORD = 0xFFFF_FFFF;
pub const CREATE_UNICODE_ENVIRONMENT: DWORD = 0x400;
pub const CREATE_NO_WINDOW: DWORD = 0x0800_0000;
pub const TOKEN_QUERY: DWORD = 0x0008;
/// TOKEN_INFORMATION_CLASS TokenElevation.
pub const TokenElevation: i32 = 20;

pub const SEE_MASK_NOCLOSEPROCESS: u32 = 0x40;
pub const SEE_MASK_NOASYNC: u32 = 0x100;
pub const SW_SHOWNORMAL: i32 = 1;

/// SHELLEXECUTEINFOW, natural alignment (shellapi.h packs it only for
/// 32-bit x86, which the SDK does not build).
pub const SHELLEXECUTEINFOW = extern struct {
    cbSize: DWORD = @sizeOf(SHELLEXECUTEINFOW),
    fMask: u32 = 0,
    hwnd: ?HWND = null,
    lpVerb: ?[*:0]const u16 = null,
    lpFile: ?[*:0]const u16 = null,
    lpParameters: ?[*:0]const u16 = null,
    lpDirectory: ?[*:0]const u16 = null,
    nShow: i32 = 0,
    hInstApp: ?*anyopaque = null,
    lpIDList: ?*anyopaque = null,
    lpClass: ?[*:0]const u16 = null,
    hkeyClass: ?HKEY = null,
    dwHotKey: DWORD = 0,
    hIconOrMonitor: ?HANDLE = null,
    hProcess: ?HANDLE = null,
};

pub const MB_OK: u32 = 0x0;
pub const MB_RETRYCANCEL: u32 = 0x5;
pub const MB_YESNO: u32 = 0x4;
pub const MB_ICONERROR: u32 = 0x10;
pub const MB_ICONQUESTION: u32 = 0x20;
pub const MB_SETFOREGROUND: u32 = 0x10000;
pub const IDYES: i32 = 6;
pub const IDRETRY: i32 = 4;

pub const COINIT_APARTMENTTHREADED: DWORD = 0x2;
pub const COINIT_DISABLE_OLE1DDE: DWORD = 0x4;
pub const CLSCTX_INPROC_SERVER: DWORD = 0x1;
pub const SHCNE_ASSOCCHANGED: i32 = 0x0800_0000;
pub const SHCNF_IDLIST: u32 = 0;
pub const VT_LPWSTR: u16 = 31;
pub const MOVEFILE_REPLACE_EXISTING: DWORD = 0x1;
pub const MOVEFILE_DELAY_UNTIL_REBOOT: DWORD = 0x4;
pub const MOVEFILE_WRITE_THROUGH: DWORD = 0x8;

pub const FOLDERID_LocalAppData = GUID.parse("F1B32785-6FBA-4FCF-9D55-7B8E7F157091");
/// The current user's Start menu Programs folder.
pub const FOLDERID_Programs = GUID.parse("A77F5D77-2E2B-44C3-A6A2-ABA601054A51");
/// Every user's Start menu Programs folder.
pub const FOLDERID_CommonPrograms = GUID.parse("0139D44E-6AFE-49F2-8690-3DAFCAE6FFB8");
/// %ProgramFiles% for this process's architecture.
pub const FOLDERID_ProgramFiles = GUID.parse("905E63B6-C1BF-494E-B29C-65B732D3D21A");
pub const CLSID_ShellLink = GUID.parse("00021401-0000-0000-C000-000000000046");
pub const IID_IShellLinkW = GUID.parse("000214F9-0000-0000-C000-000000000046");
pub const IID_IPersistFile = GUID.parse("0000010B-0000-0000-C000-000000000046");
pub const IID_IPropertyStore = GUID.parse("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99");
pub const PKEY_AppUserModel_ID: PROPERTYKEY = .{ .fmtid = GUID.parse("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"), .pid = 5 };

pub const IUnknownVtbl = extern struct {
    QueryInterface: *const fn (*anyopaque, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*anyopaque) callconv(.winapi) u32,
    Release: *const fn (*anyopaque) callconv(.winapi) u32,
};

pub const IShellLinkW = extern struct {
    vtable: *const Vtbl,
    pub const Vtbl = extern struct {
        unknown: IUnknownVtbl,
        GetPath: *const anyopaque,
        GetIDList: *const anyopaque,
        SetIDList: *const anyopaque,
        GetDescription: *const anyopaque,
        SetDescription: *const fn (*IShellLinkW, [*:0]const u16) callconv(.winapi) HRESULT,
        GetWorkingDirectory: *const anyopaque,
        SetWorkingDirectory: *const fn (*IShellLinkW, [*:0]const u16) callconv(.winapi) HRESULT,
        GetArguments: *const anyopaque,
        SetArguments: *const fn (*IShellLinkW, [*:0]const u16) callconv(.winapi) HRESULT,
        GetHotkey: *const anyopaque,
        SetHotkey: *const anyopaque,
        GetShowCmd: *const anyopaque,
        SetShowCmd: *const anyopaque,
        GetIconLocation: *const anyopaque,
        SetIconLocation: *const fn (*IShellLinkW, [*:0]const u16, i32) callconv(.winapi) HRESULT,
        SetRelativePath: *const anyopaque,
        Resolve: *const anyopaque,
        SetPath: *const fn (*IShellLinkW, [*:0]const u16) callconv(.winapi) HRESULT,
    };
};

pub const IPersistFile = extern struct {
    vtable: *const Vtbl,
    pub const Vtbl = extern struct {
        unknown: IUnknownVtbl,
        GetClassID: *const anyopaque,
        IsDirty: *const anyopaque,
        Load: *const anyopaque,
        Save: *const fn (*IPersistFile, [*:0]const u16, BOOL) callconv(.winapi) HRESULT,
        SaveCompleted: *const anyopaque,
        GetCurFile: *const anyopaque,
    };
};

pub const IPropertyStore = extern struct {
    vtable: *const Vtbl,
    pub const Vtbl = extern struct {
        unknown: IUnknownVtbl,
        GetCount: *const anyopaque,
        GetAt: *const anyopaque,
        GetValue: *const anyopaque,
        SetValue: *const fn (*IPropertyStore, *const PROPERTYKEY, *const PROPVARIANT) callconv(.winapi) HRESULT,
        Commit: *const fn (*IPropertyStore) callconv(.winapi) HRESULT,
    };
};

/// VARIANT, 16 bytes on 32-bit and 24 bytes on 64-bit Windows; only the
/// VT_EMPTY, VT_I4 and VT_BSTR forms are used here.
pub const VARIANT = extern struct {
    vt: u16 = VT_EMPTY,
    reserved1: u16 = 0,
    reserved2: u16 = 0,
    reserved3: u16 = 0,
    value: [2]usize = .{ 0, 0 },
};
pub const VT_EMPTY: u16 = 0;
pub const VT_I4: u16 = 3;
pub const VT_BSTR: u16 = 8;
pub const BSTR = [*:0]u16;

pub const CLSCTX_ALL: DWORD = 0x17;
/// ShellWindowTypeConstants.SWC_DESKTOP and
/// ShellWindowFindWindowOptions.SWFO_NEEDDISPATCH (exdisp.h).
pub const SWC_DESKTOP: i32 = 8;
pub const SWFO_NEEDDISPATCH: i32 = 1;
/// SVGIO_BACKGROUND (shobjidl.h).
pub const SVGIO_BACKGROUND: u32 = 0;

pub const CLSID_ShellWindows = GUID.parse("9BA05972-F6A8-11CF-A442-00A0C90A8F39");
pub const IID_IShellWindows = GUID.parse("85CB6900-4D95-11CF-960C-0080C7F4EE85");
pub const IID_IServiceProvider = GUID.parse("6D5140C1-7436-11CE-8034-00AA006009FA");
pub const SID_STopLevelBrowser = GUID.parse("4C96BE40-915C-11CF-99D3-00AA004AE837");
pub const IID_IShellBrowser = GUID.parse("000214E2-0000-0000-C000-000000000046");
pub const IID_IDispatch = GUID.parse("00020400-0000-0000-C000-000000000046");
pub const IID_IShellFolderViewDual = GUID.parse("E7A1AF80-4D96-11CF-960C-0080C7F4EE85");
pub const IID_IShellDispatch2 = GUID.parse("A4C6892C-3BA9-11D2-9DEA-00C04FB16162");

/// The IUnknown and IDispatch slots every dual interface below starts with.
pub const IDispatchVtbl = extern struct {
    unknown: IUnknownVtbl,
    GetTypeInfoCount: *const anyopaque,
    GetTypeInfo: *const anyopaque,
    GetIDsOfNames: *const anyopaque,
    Invoke: *const anyopaque,
};

/// The slots are in exdisp.h, shobjidl.h and shldisp.h order; the test
/// below pins the index of each method used.
pub const IShellWindows = extern struct {
    vtable: *const Vtbl,
    pub const Vtbl = extern struct {
        dispatch: IDispatchVtbl,
        get_Count: *const anyopaque,
        Item: *const anyopaque,
        _NewEnum: *const anyopaque,
        Register: *const anyopaque,
        RegisterPending: *const anyopaque,
        Revoke: *const anyopaque,
        OnNavigate: *const anyopaque,
        OnActivated: *const anyopaque,
        FindWindowSW: *const fn (*IShellWindows, *const VARIANT, *const VARIANT, i32, *i32, i32, *?*anyopaque) callconv(.winapi) HRESULT,
    };
};

pub const IServiceProvider = extern struct {
    vtable: *const Vtbl,
    pub const Vtbl = extern struct {
        unknown: IUnknownVtbl,
        QueryService: *const fn (*IServiceProvider, *const GUID, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    };
};

pub const IShellBrowser = extern struct {
    vtable: *const Vtbl,
    pub const Vtbl = extern struct {
        unknown: IUnknownVtbl,
        GetWindow: *const anyopaque,
        ContextSensitiveHelp: *const anyopaque,
        InsertMenusSB: *const anyopaque,
        SetMenuSB: *const anyopaque,
        RemoveMenusSB: *const anyopaque,
        SetStatusTextSB: *const anyopaque,
        EnableModelessSB: *const anyopaque,
        TranslateAcceleratorSB: *const anyopaque,
        BrowseObject: *const anyopaque,
        GetViewStateStream: *const anyopaque,
        GetControlWindow: *const anyopaque,
        SendControlMsg: *const anyopaque,
        QueryActiveShellView: *const fn (*IShellBrowser, *?*anyopaque) callconv(.winapi) HRESULT,
    };
};

pub const IShellView = extern struct {
    vtable: *const Vtbl,
    pub const Vtbl = extern struct {
        unknown: IUnknownVtbl,
        GetWindow: *const anyopaque,
        ContextSensitiveHelp: *const anyopaque,
        TranslateAccelerator: *const anyopaque,
        EnableModeless: *const anyopaque,
        UIActivate: *const anyopaque,
        Refresh: *const anyopaque,
        CreateViewWindow: *const anyopaque,
        DestroyViewWindow: *const anyopaque,
        GetCurrentInfo: *const anyopaque,
        AddPropertySheetPages: *const anyopaque,
        SaveViewState: *const anyopaque,
        SelectItem: *const anyopaque,
        GetItemObject: *const fn (*IShellView, u32, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    };
};

pub const IShellFolderViewDual = extern struct {
    vtable: *const Vtbl,
    pub const Vtbl = extern struct {
        dispatch: IDispatchVtbl,
        get_Application: *const fn (*IShellFolderViewDual, *?*anyopaque) callconv(.winapi) HRESULT,
    };
};

pub const IShellDispatch2 = extern struct {
    vtable: *const Vtbl,
    pub const Vtbl = extern struct {
        dispatch: IDispatchVtbl,
        /// IShellDispatch: get_Application through ControlPanelItem.
        shell_dispatch: [23]*const anyopaque,
        IsRestricted: *const anyopaque,
        ShellExecute: *const fn (*IShellDispatch2, BSTR, VARIANT, VARIANT, VARIANT, VARIANT) callconv(.winapi) HRESULT,
    };
};

/// Releases a COM interface pointer through its IUnknown slots.
fn release(object: *anyopaque) void {
    const vtable: *const *const IUnknownVtbl = @ptrCast(@alignCast(object));
    _ = vtable.*.Release(object);
}

fn queryInterface(object: *anyopaque, iid: *const GUID) ?*anyopaque {
    const vtable: *const *const IUnknownVtbl = @ptrCast(@alignCast(object));
    var result: ?*anyopaque = null;
    if (vtable.*.QueryInterface(object, iid, &result) < 0) return null;
    return result;
}

/// Starts `file` in `directory` through the desktop's shell, so it runs
/// as the signed-in user even when this process is elevated: the shell
/// window's IShellDispatch2::ShellExecute, the approach of Raymond Chen's
/// "How can I launch an unelevated process from my elevated process"
/// (The Old New Thing, 2013), which Tauri's and electron-builder's NSIS
/// plugins also take. False when there is no desktop shell to ask.
pub fn shellExecuteAsDesktopUser(file: [*:0]const u16, directory: [*:0]const u16) bool {
    const initialized = CoInitializeEx(null, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
    defer if (initialized >= 0) CoUninitialize();

    var windows_object: ?*anyopaque = null;
    if (CoCreateInstance(&CLSID_ShellWindows, null, CLSCTX_ALL, &IID_IShellWindows, &windows_object) < 0) return false;
    const shell_windows: *IShellWindows = @ptrCast(@alignCast(windows_object orelse return false));
    defer release(shell_windows);

    // CSIDL_DESKTOP (0) as a VT_I4 location: the desktop window.
    const location: VARIANT = .{ .vt = VT_I4 };
    const location_root: VARIANT = .{};
    var hwnd: i32 = 0;
    var desktop: ?*anyopaque = null;
    if (shell_windows.vtable.FindWindowSW(shell_windows, &location, &location_root, SWC_DESKTOP, &hwnd, SWFO_NEEDDISPATCH, &desktop) != 0) return false;
    const desktop_object = desktop orelse return false;
    defer release(desktop_object);

    const provider: *IServiceProvider = @ptrCast(@alignCast(queryInterface(desktop_object, &IID_IServiceProvider) orelse return false));
    defer release(provider);
    var browser_object: ?*anyopaque = null;
    if (provider.vtable.QueryService(provider, &SID_STopLevelBrowser, &IID_IShellBrowser, &browser_object) < 0) return false;
    const browser: *IShellBrowser = @ptrCast(@alignCast(browser_object orelse return false));
    defer release(browser);

    var view_object: ?*anyopaque = null;
    if (browser.vtable.QueryActiveShellView(browser, &view_object) < 0) return false;
    const view: *IShellView = @ptrCast(@alignCast(view_object orelse return false));
    defer release(view);
    var background: ?*anyopaque = null;
    if (view.vtable.GetItemObject(view, SVGIO_BACKGROUND, &IID_IDispatch, &background) < 0) return false;
    const background_object = background orelse return false;
    defer release(background_object);

    const folder_view: *IShellFolderViewDual = @ptrCast(@alignCast(queryInterface(background_object, &IID_IShellFolderViewDual) orelse return false));
    defer release(folder_view);
    var application: ?*anyopaque = null;
    if (folder_view.vtable.get_Application(folder_view, &application) < 0) return false;
    const application_object = application orelse return false;
    defer release(application_object);
    const shell: *IShellDispatch2 = @ptrCast(@alignCast(queryInterface(application_object, &IID_IShellDispatch2) orelse return false));
    defer release(shell);

    const file_b = SysAllocString(file) orelse return false;
    defer SysFreeString(file_b);
    const empty_b = SysAllocString(std.unicode.utf8ToUtf16LeStringLiteral("")) orelse return false;
    defer SysFreeString(empty_b);
    const directory_b = SysAllocString(directory) orelse return false;
    defer SysFreeString(directory_b);
    var arguments: VARIANT = .{ .vt = VT_BSTR };
    arguments.value[0] = @intFromPtr(empty_b);
    var working_directory: VARIANT = .{ .vt = VT_BSTR };
    working_directory.value[0] = @intFromPtr(directory_b);
    var operation: VARIANT = .{ .vt = VT_BSTR };
    operation.value[0] = @intFromPtr(empty_b);
    var show: VARIANT = .{ .vt = VT_I4 };
    show.value[0] = @intCast(SW_SHOWNORMAL);
    return shell.vtable.ShellExecute(shell, file_b, arguments, working_directory, operation, show) >= 0;
}

pub extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;
pub extern "kernel32" fn GetModuleFileNameW(hModule: ?HANDLE, lpFilename: [*]u16, nSize: DWORD) callconv(.winapi) DWORD;
pub extern "kernel32" fn GetCommandLineW() callconv(.winapi) [*:0]u16;
pub extern "kernel32" fn CreateProcessW(
    lpApplicationName: ?[*:0]const u16,
    lpCommandLine: ?[*:0]u16,
    lpProcessAttributes: ?*anyopaque,
    lpThreadAttributes: ?*anyopaque,
    bInheritHandles: BOOL,
    dwCreationFlags: DWORD,
    lpEnvironment: ?*anyopaque,
    lpCurrentDirectory: ?[*:0]const u16,
    lpStartupInfo: *STARTUPINFOW,
    lpProcessInformation: *PROCESS_INFORMATION,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
pub extern "kernel32" fn GetExitCodeProcess(hProcess: HANDLE, lpExitCode: *DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetProcessId(Process: HANDLE) callconv(.winapi) DWORD;
pub extern "kernel32" fn WaitForSingleObject(hHandle: HANDLE, dwMilliseconds: DWORD) callconv(.winapi) DWORD;
pub extern "kernel32" fn CreateMutexW(lpMutexAttributes: ?*anyopaque, bInitialOwner: BOOL, lpName: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn ReleaseMutex(hMutex: HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn OpenProcess(dwDesiredAccess: DWORD, bInheritHandle: BOOL, dwProcessId: DWORD) callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) DWORD;
pub extern "kernel32" fn K32EnumProcesses(lpidProcess: [*]DWORD, cb: DWORD, lpcbNeeded: *DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn QueryFullProcessImageNameW(hProcess: HANDLE, dwFlags: DWORD, lpExeName: [*]u16, lpdwSize: *DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn CopyFileW(lpExistingFileName: [*:0]const u16, lpNewFileName: [*:0]const u16, bFailIfExists: BOOL) callconv(.winapi) BOOL;
pub extern "kernel32" fn MoveFileExW(lpExistingFileName: [*:0]const u16, lpNewFileName: ?[*:0]const u16, dwFlags: DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn DeleteFileW(lpFileName: [*:0]const u16) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetTempPathW(nBufferLength: DWORD, lpBuffer: [*]u16) callconv(.winapi) DWORD;
pub extern "kernel32" fn GetSystemDirectoryW(lpBuffer: [*]u16, uSize: u32) callconv(.winapi) u32;
pub extern "kernel32" fn Sleep(dwMilliseconds: DWORD) callconv(.winapi) void;

pub extern "user32" fn MessageBoxW(hWnd: ?HWND, lpText: [*:0]const u16, lpCaption: [*:0]const u16, uType: u32) callconv(.winapi) i32;
pub extern "user32" fn AllowSetForegroundWindow(dwProcessId: DWORD) callconv(.winapi) BOOL;

pub extern "shell32" fn SHGetKnownFolderPath(rfid: *const GUID, dwFlags: DWORD, hToken: ?HANDLE, ppszPath: *?[*:0]u16) callconv(.winapi) HRESULT;
pub extern "shell32" fn ShellExecuteExW(pExecInfo: *SHELLEXECUTEINFOW) callconv(.winapi) BOOL;
pub extern "shell32" fn SHChangeNotify(wEventId: i32, uFlags: u32, dwItem1: ?*const anyopaque, dwItem2: ?*const anyopaque) callconv(.winapi) void;

pub extern "ole32" fn CoInitializeEx(pvReserved: ?*anyopaque, dwCoInit: DWORD) callconv(.winapi) HRESULT;
pub extern "ole32" fn CoUninitialize() callconv(.winapi) void;
pub extern "ole32" fn CoCreateInstance(rclsid: *const GUID, pUnkOuter: ?*anyopaque, dwClsContext: DWORD, riid: *const GUID, ppv: *?*anyopaque) callconv(.winapi) HRESULT;
pub extern "ole32" fn CoTaskMemFree(pv: ?*anyopaque) callconv(.winapi) void;

pub extern "oleaut32" fn SysAllocString(psz: [*:0]const u16) callconv(.winapi) ?BSTR;
pub extern "oleaut32" fn SysFreeString(bstrString: ?BSTR) callconv(.winapi) void;

pub extern "urlmon" fn URLDownloadToFileW(pCaller: ?*anyopaque, szURL: [*:0]const u16, szFileName: [*:0]const u16, dwReserved: DWORD, lpfnCB: ?*anyopaque) callconv(.winapi) HRESULT;

pub const FILETIME = extern struct {
    dwLowDateTime: DWORD = 0,
    dwHighDateTime: DWORD = 0,
};

pub const INVALID_HANDLE_VALUE: HANDLE = @ptrFromInt(std.math.maxInt(usize));
pub const FILE_READ_ATTRIBUTES: DWORD = 0x80;
pub const FILE_SHARE_ALL: DWORD = 0x7;
pub const OPEN_EXISTING: DWORD = 3;
pub const FILE_FLAG_BACKUP_SEMANTICS: DWORD = 0x0200_0000;
/// GetFinalPathNameByHandleW: the normalized name under the NT device path
/// (\Device\HarddiskVolume3\...), which every volume has, mounted at a
/// drive letter or not.
pub const FILE_NAME_NORMALIZED_NT: DWORD = 0x2;
pub const PROCESS_TERMINATE: DWORD = 0x0001;

pub extern "kernel32" fn CreateFileW(
    lpFileName: [*:0]const u16,
    dwDesiredAccess: DWORD,
    dwShareMode: DWORD,
    lpSecurityAttributes: ?*anyopaque,
    dwCreationDisposition: DWORD,
    dwFlagsAndAttributes: DWORD,
    hTemplateFile: ?HANDLE,
) callconv(.winapi) HANDLE;
pub extern "kernel32" fn GetFullPathNameW(lpFileName: [*:0]const u16, nBufferLength: DWORD, lpBuffer: [*]u16, lpFilePart: ?*?[*]u16) callconv(.winapi) DWORD;
pub extern "kernel32" fn GetFinalPathNameByHandleW(hFile: HANDLE, lpszFilePath: [*]u16, cchFilePath: DWORD, dwFlags: DWORD) callconv(.winapi) DWORD;
pub extern "kernel32" fn GetProcessTimes(hProcess: HANDLE, lpCreationTime: *FILETIME, lpExitTime: *FILETIME, lpKernelTime: *FILETIME, lpUserTime: *FILETIME) callconv(.winapi) BOOL;
pub extern "kernel32" fn TerminateProcess(hProcess: HANDLE, uExitCode: u32) callconv(.winapi) BOOL;

// Restart Manager (rstrtmgr.dll, Windows Vista and later).

/// CCH_RM_SESSION_KEY + 1.
pub const RM_SESSION_KEY_LEN: usize = 33;
pub const ERROR_MORE_DATA: DWORD = 234;

pub const RM_UNIQUE_PROCESS = extern struct {
    dwProcessId: DWORD,
    ProcessStartTime: FILETIME,
};

pub const RM_PROCESS_INFO = extern struct {
    Process: RM_UNIQUE_PROCESS,
    /// CCH_RM_MAX_APP_NAME + 1.
    strAppName: [256]WCHAR,
    /// CCH_RM_MAX_SVC_NAME + 1.
    strServiceShortName: [64]WCHAR,
    ApplicationType: i32,
    AppStatus: u32,
    TSSessionId: DWORD,
    bRestartable: BOOL,
};

pub extern "rstrtmgr" fn RmStartSession(pSessionHandle: *DWORD, dwSessionFlags: DWORD, strSessionKey: [*]u16) callconv(.winapi) DWORD;
pub extern "rstrtmgr" fn RmEndSession(dwSessionHandle: DWORD) callconv(.winapi) DWORD;
pub extern "rstrtmgr" fn RmRegisterResources(
    dwSessionHandle: DWORD,
    nFiles: u32,
    rgsFileNames: ?[*]const [*:0]const u16,
    nApplications: u32,
    rgApplications: ?[*]const RM_UNIQUE_PROCESS,
    nServices: u32,
    rgsServiceNames: ?[*]const [*:0]const u16,
) callconv(.winapi) DWORD;
pub extern "rstrtmgr" fn RmGetList(dwSessionHandle: DWORD, pnProcInfoNeeded: *u32, pnProcInfo: *u32, rgAffectedApps: ?[*]RM_PROCESS_INFO, lpdwRebootReasons: *DWORD) callconv(.winapi) DWORD;
/// lActionFlags 0 asks each application to close (WM_QUERYENDSESSION
/// with ENDSESSION_CLOSEAPP, or a console control event) and fails with
/// ERROR_FAIL_SHUTDOWN when one refuses.
pub extern "rstrtmgr" fn RmShutdown(dwSessionHandle: DWORD, lActionFlags: u32, fnStatus: ?*const anyopaque) callconv(.winapi) DWORD;

pub extern "advapi32" fn RegCreateKeyExW(hKey: HKEY, lpSubKey: [*:0]const u16, Reserved: DWORD, lpClass: ?[*:0]const u16, dwOptions: DWORD, samDesired: DWORD, lpSecurityAttributes: ?*anyopaque, phkResult: *HKEY, lpdwDisposition: ?*DWORD) callconv(.winapi) i32;
pub extern "advapi32" fn RegOpenKeyExW(hKey: HKEY, lpSubKey: [*:0]const u16, ulOptions: DWORD, samDesired: DWORD, phkResult: *HKEY) callconv(.winapi) i32;
pub extern "advapi32" fn RegSetValueExW(hKey: HKEY, lpValueName: ?[*:0]const u16, Reserved: DWORD, dwType: DWORD, lpData: [*]const u8, cbData: DWORD) callconv(.winapi) i32;
pub extern "advapi32" fn RegQueryValueExW(hKey: HKEY, lpValueName: ?[*:0]const u16, lpReserved: ?*DWORD, lpType: ?*DWORD, lpData: ?[*]u8, lpcbData: ?*DWORD) callconv(.winapi) i32;
pub extern "advapi32" fn RegDeleteValueW(hKey: HKEY, lpValueName: ?[*:0]const u16) callconv(.winapi) i32;
pub extern "advapi32" fn RegDeleteTreeW(hKey: HKEY, lpSubKey: ?[*:0]const u16) callconv(.winapi) i32;
pub extern "advapi32" fn RegDeleteKeyW(hKey: HKEY, lpSubKey: [*:0]const u16) callconv(.winapi) i32;
pub extern "advapi32" fn RegQueryInfoKeyW(
    hKey: HKEY,
    lpClass: ?[*]u16,
    lpcchClass: ?*DWORD,
    lpReserved: ?*DWORD,
    lpcSubKeys: ?*DWORD,
    lpcbMaxSubKeyLen: ?*DWORD,
    lpcbMaxClassLen: ?*DWORD,
    lpcValues: ?*DWORD,
    lpcbMaxValueNameLen: ?*DWORD,
    lpcbMaxValueLen: ?*DWORD,
    lpcbSecurityDescriptor: ?*DWORD,
    lpftLastWriteTime: ?*anyopaque,
) callconv(.winapi) i32;
pub extern "advapi32" fn RegCloseKey(hKey: HKEY) callconv(.winapi) i32;
pub extern "advapi32" fn OpenProcessToken(ProcessHandle: HANDLE, DesiredAccess: DWORD, TokenHandle: *HANDLE) callconv(.winapi) BOOL;
pub extern "advapi32" fn GetTokenInformation(TokenHandle: HANDLE, TokenInformationClass: i32, TokenInformation: ?*anyopaque, TokenInformationLength: DWORD, ReturnLength: *DWORD) callconv(.winapi) BOOL;

/// Whether this process runs with an elevated (administrator) token.
pub fn isElevated() bool {
    var token: HANDLE = undefined;
    if (OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token) == 0) return false;
    defer _ = CloseHandle(token);
    var elevated: DWORD = 0;
    var size: DWORD = 0;
    if (GetTokenInformation(token, TokenElevation, &elevated, @sizeOf(DWORD), &size) == 0) return false;
    return elevated != 0;
}

/// Starts `file` with `parameters` through the UAC prompt and answers its
/// process. Blocks until the user answers the prompt.
pub fn startElevated(file: [*:0]const u16, parameters: ?[*:0]const u16) error{ ElevationCancelled, ElevationFailed }!HANDLE {
    // The shell may hand the request to COM components.
    const initialized = CoInitializeEx(null, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
    defer if (initialized >= 0) CoUninitialize();
    var info: SHELLEXECUTEINFOW = .{
        .fMask = SEE_MASK_NOCLOSEPROCESS | SEE_MASK_NOASYNC,
        .lpVerb = std.unicode.utf8ToUtf16LeStringLiteral("runas"),
        .lpFile = file,
        .lpParameters = parameters,
        .nShow = SW_SHOWNORMAL,
    };
    if (ShellExecuteExW(&info) == 0) return if (GetLastError() == ERROR_CANCELLED) error.ElevationCancelled else error.ElevationFailed;
    return info.hProcess orelse error.ElevationFailed;
}

test "GUIDs parse from their registry form" {
    const guid = GUID.parse("00021401-0000-0000-C000-000000000046");
    try std.testing.expectEqual(@as(u32, 0x00021401), guid.data1);
    try std.testing.expectEqual(@as(u8, 0xC0), guid.data4[0]);
    try std.testing.expectEqual(@as(u8, 0x46), guid.data4[7]);
    try std.testing.expectEqual(@as(usize, if (@sizeOf(usize) == 8) 24 else 16), @sizeOf(PROPVARIANT));
    if (@sizeOf(usize) == 8) try std.testing.expectEqual(@as(usize, 112), @sizeOf(SHELLEXECUTEINFOW));
}

test "Restart Manager records match their header layout" {
    // restartmanager.h: the same on every architecture.
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(RM_UNIQUE_PROCESS));
    try std.testing.expectEqual(@as(usize, 668), @sizeOf(RM_PROCESS_INFO));
    try std.testing.expectEqual(@as(usize, 524), @offsetOf(RM_PROCESS_INFO, "strServiceShortName"));
    try std.testing.expectEqual(@as(usize, 652), @offsetOf(RM_PROCESS_INFO, "ApplicationType"));
}

test "the shell interfaces put each method in its header slot" {
    const slot = @sizeOf(usize);
    try std.testing.expectEqual(@as(usize, if (slot == 8) 24 else 16), @sizeOf(VARIANT));
    // Indices from the C vtables in exdisp.h, shobjidl.h and shldisp.h.
    try std.testing.expectEqual(15 * slot, @offsetOf(IShellWindows.Vtbl, "FindWindowSW"));
    try std.testing.expectEqual(3 * slot, @offsetOf(IServiceProvider.Vtbl, "QueryService"));
    try std.testing.expectEqual(15 * slot, @offsetOf(IShellBrowser.Vtbl, "QueryActiveShellView"));
    try std.testing.expectEqual(15 * slot, @offsetOf(IShellView.Vtbl, "GetItemObject"));
    try std.testing.expectEqual(7 * slot, @offsetOf(IShellFolderViewDual.Vtbl, "get_Application"));
    try std.testing.expectEqual(31 * slot, @offsetOf(IShellDispatch2.Vtbl, "ShellExecute"));
}
