//! The Windows installer `native package --installer` builds: an NSIS
//! script generated from the install image and the manifest's `installer`
//! object, compiled with makensis.
//!
//! The installer is an MUI2 wizard (welcome, license, install mode,
//! directory, Start menu folder, progress, finish) built only from what
//! ships with NSIS. It lays the app down in the layout the launcher and
//! the updater rely on (src/windows_install):
//!
//!   <root>\<name>.exe   the launcher, from the image's native-launcher.exe
//!   <root>\app\         the install image, native-install.json included
//!   <root>\uninstall.exe
//!
//! and records it under the same uninstall key, in HKCU for the current
//! user or HKLM for all users: the updater recognizes an installation for
//! all users by HKLM's InstallLocation naming its root. What NSIS's own
//! plugins cannot do (whether the app runs and closing it, whose image a
//! folder holds, moving the installed version aside before replacing or
//! removing it, shortcuts with an AppUserModelID, starting the app as the
//! signed-in user, downloading over HTTPS) the image's own launcher does,
//! as `<launcher> --installer-helper <verb>` (src/windows_install/main.zig).
//! The uninstaller runs a copy of the installed launcher from its plugins
//! folder, so the launcher itself can move aside.
//!
//! Exit codes, silent or not: 0 done; 1 failed; 2 the app is running (a
//! silent run never closes it); 3 the user cancelled; 4 another program
//! holds files of the installed version, which stays as it was; 3010 the
//! uninstaller removed the app but files in use are left until the next
//! sign-in (or restart, for all users).
//!
//! Everything here but `find`, `version` and `compile` is pure, so the
//! generated script is tested on every host; makensis 3.08 or later is
//! needed only to compile it.

const std = @import("std");
const builtin = @import("builtin");
const install_config = @import("windows_install_config");

pub const InstallMode = enum {
    /// The current user, under %LOCALAPPDATA%\Programs, never elevated.
    current_user,
    /// Every user, under %ProgramFiles%, with administrator approval.
    per_machine,
    /// The user picks on the MultiUser install-mode page; only an
    /// administrator can pick every user.
    both,
};

pub const WebView2Mode = enum {
    /// Download Microsoft's Evergreen bootstrapper when the runtime is
    /// missing or older than the minimum.
    download_bootstrapper,
    /// Never check.
    skip,
};

pub const Arch = enum { x86_64, aarch64 };

/// Where makensis runs: decides path separators in the script and how
/// `!finalize` quotes the sign command for the system shell.
pub const Host = enum {
    windows,
    posix,

    pub fn current() Host {
        return if (builtin.os.tag == .windows) .windows else .posix;
    }
};

/// The oldest makensis that compiles the script: `!uninstfinalize`
/// arrived in 3.08.
pub const min_version: Version = .{ .major = 3, .minor = 8 };

/// The installer's interface languages, in the manifest's BCP 47 tags.
/// Each carries the installer's own messages; NSIS supplies the rest.
pub const Language = struct {
    tag: []const u8,
    /// The NSIS language file (Contrib\Language files\<name>.nlf).
    nsis_name: []const u8,
    /// The `${LANG_...}` define its language file declares.
    lang_id: []const u8,
    strings: Strings,
};

/// The installer's own messages. `$(^Name)` is the app's display name and
/// `$INSTDIR` the chosen folder.
pub const Strings = struct {
    running: []const u8,
    running_close_failed: []const u8,
    /// `$R1` is the list of programs, one per line.
    files_in_use: []const u8,
    files_in_use_unknown: []const u8,
    uninstall_left_sign_in: []const u8,
    uninstall_left_restart: []const u8,
    uninstall_left_manual: []const u8,
    user_install_exists: []const u8,
    admin_required: []const u8,
    uninstall_admin_required: []const u8,
    folder_not_writable: []const u8,
    folder_holds_other: []const u8,
    folder_query_failed: []const u8,
    folder_unreadable: []const u8,
    folder_check_start_failed: []const u8,
    folder_check_failed: []const u8,
    folder_is_root: []const u8,
    remove_failed: []const u8,
    desktop_shortcut: []const u8,
    webview2_installing: []const u8,
    webview2_failed: []const u8,
    webview2_update_failed: []const u8,
    wrong_arch: []const u8,
};

pub const languages = [_]Language{
    .{ .tag = "en-US", .nsis_name = "English", .lang_id = "LANG_ENGLISH", .strings = .{
        .running = "$(^Name) is running. Choose OK to close it and continue.",
        .running_close_failed = "$(^Name) could not be closed. Close it, then choose Retry to continue.",
        .files_in_use = "These programs are using files of $(^Name) in $INSTDIR:$\\r$\\n$\\r$\\n$R1$\\r$\\nClose them, then choose Retry. Nothing has been changed yet.",
        .files_in_use_unknown = "Another program is using files of $(^Name) in $INSTDIR. Close it, then choose Retry. Nothing has been changed yet.",
        .uninstall_left_sign_in = "Some files in $INSTDIR are in use and could not be removed yet. Windows removes them the next time you sign in.",
        .uninstall_left_restart = "Some files in $INSTDIR are in use and could not be removed yet. Windows removes them the next time it restarts.",
        .uninstall_left_manual = "Some files in $INSTDIR are in use and could not be removed. Delete the folder once they are no longer in use.",
        .user_install_exists = "$(^Name) is already installed for your account only. Uninstall it in Settings > Apps, then run this installer again to install it for all users.",
        .admin_required = "Installing $(^Name) for all users needs administrator rights.",
        .uninstall_admin_required = "Removing $(^Name) needs administrator rights.",
        .folder_not_writable = "You do not have permission to write to $INSTDIR. Choose another folder.",
        .folder_holds_other = "$INSTDIR already holds another app. Choose another folder.",
        .folder_query_failed = "The installer could not read the attributes of $INSTDIR (Windows error $1). Check your permissions or choose another folder.",
        .folder_unreadable = "The installer could not list the contents of $INSTDIR (Windows error $1). Check your permissions or choose another folder.",
        .folder_check_start_failed = "The installer could not check $INSTDIR because the setup helper could not start. Check whether security software blocked it.",
        .folder_check_failed = "The installer could not check $INSTDIR because the setup helper exited with code $0.",
        .folder_is_root = "Choose a folder for $(^Name), not the root of a drive.",
        .remove_failed = "The installed version in $INSTDIR could not be removed. Close the programs using it, then try again.",
        .desktop_shortcut = "Create a desktop shortcut",
        .webview2_installing = "Installing Microsoft Edge WebView2 Runtime...",
        .webview2_failed = "Microsoft Edge WebView2 Runtime could not be installed. $(^Name) needs it to run.",
        .webview2_update_failed = "Microsoft Edge WebView2 Runtime could not be updated. Parts of $(^Name) may not work until it is.",
        .wrong_arch = "This installer is for another processor type. Download the $(^Name) installer for this computer.",
    } },
    .{ .tag = "zh-CN", .nsis_name = "SimpChinese", .lang_id = "LANG_SIMPCHINESE", .strings = .{
        .running = "$(^Name) 正在运行。点击“确定”将其关闭并继续。",
        .running_close_failed = "无法关闭 $(^Name)。请手动关闭它，然后点击“重试”继续。",
        .files_in_use = "以下程序正在使用 $INSTDIR 中 $(^Name) 的文件：$\\r$\\n$\\r$\\n$R1$\\r$\\n请关闭这些程序，然后点击“重试”。目前尚未做任何更改。",
        .files_in_use_unknown = "另一个程序正在使用 $INSTDIR 中 $(^Name) 的文件。请关闭它，然后点击“重试”。目前尚未做任何更改。",
        .uninstall_left_sign_in = "$INSTDIR 中有些文件正在使用，暂时无法删除。Windows 会在你下次登录时删除它们。",
        .uninstall_left_restart = "$INSTDIR 中有些文件正在使用，暂时无法删除。Windows 会在下次重启时删除它们。",
        .uninstall_left_manual = "$INSTDIR 中有些文件正在使用，无法删除。请在它们不再被使用后手动删除该文件夹。",
        .user_install_exists = "$(^Name) 已仅为你的账户安装。请先在“设置 > 应用”中将其卸载，然后重新运行此安装程序，为所有用户安装。",
        .admin_required = "为所有用户安装 $(^Name) 需要管理员权限。",
        .uninstall_admin_required = "卸载 $(^Name) 需要管理员权限。",
        .folder_not_writable = "你没有写入 $INSTDIR 的权限。请选择其他文件夹。",
        .folder_holds_other = "$INSTDIR 中已有其他应用。请选择其他文件夹。",
        .folder_query_failed = "安装程序无法读取 $INSTDIR 的属性（Windows 错误代码 $1）。请检查访问权限或选择其他文件夹。",
        .folder_unreadable = "安装程序无法列出 $INSTDIR 的内容（Windows 错误代码 $1）。请检查访问权限或选择其他文件夹。",
        .folder_check_start_failed = "安装程序无法检查 $INSTDIR，因为辅助程序未能启动。请检查安全软件是否拦截了它。",
        .folder_check_failed = "安装程序无法检查 $INSTDIR，辅助程序异常退出，退出码为 $0。",
        .folder_is_root = "请为 $(^Name) 选择一个文件夹，而不是驱动器的根目录。",
        .remove_failed = "无法移除 $INSTDIR 中已安装的版本。请关闭正在使用它的程序，然后重试。",
        .desktop_shortcut = "创建桌面快捷方式",
        .webview2_installing = "正在安装 Microsoft Edge WebView2 运行时...",
        .webview2_failed = "无法安装 Microsoft Edge WebView2 运行时。$(^Name) 需要它才能运行。",
        .webview2_update_failed = "无法更新 Microsoft Edge WebView2 运行时。在更新之前，$(^Name) 的部分功能可能无法使用。",
        .wrong_arch = "此安装程序适用于其他处理器类型。请下载适用于这台电脑的 $(^Name) 安装程序。",
    } },
};

/// The manifest's default: English, then Simplified Chinese. The
/// installer shows the system's language when it has it and the first
/// one otherwise.
pub const default_languages = [_][]const u8{ "en-US", "zh-CN" };

pub fn findLanguage(tag: []const u8) ?*const Language {
    for (&languages) |*language| {
        if (std.ascii.eqlIgnoreCase(language.tag, tag)) return language;
    }
    return null;
}

/// One file or directory of the install image, relative to the image
/// root with `/` separators.
pub const ImageEntry = struct {
    path: []const u8,
    kind: enum { file, directory },
    size: u64 = 0,
};

/// The Evergreen WebView2 runtime's client key, under HKLM's 32-bit view
/// (machine-wide) or HKCU (per user); its `pv` value is the installed
/// version, empty or 0.0.0.0 when there is none. Microsoft's "Detect if a
/// WebView2 Runtime is already installed", as Tauri's installer reads it.
pub const webview2_client_key = "SOFTWARE\\Microsoft\\EdgeUpdate\\Clients\\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}";
pub const webview2_app_guid = "{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}";

pub const Script = struct {
    bundle_id: []const u8,
    /// The manifest's short name: the launcher is `<name>.exe`.
    name: []const u8,
    display_name: []const u8,
    version: []const u8,
    publisher: []const u8 = "",
    /// The install folder and shortcut name (install_config.installFolderName).
    folder_name: []const u8,
    arch: Arch,
    host: Host = Host.current(),
    /// The install image (the artifact directory), absolute.
    image_dir: []const u8,
    /// Every file and empty directory of the image, sorted; `install/`
    /// (the portable registration script) is not part of it.
    image: []const ImageEntry,
    /// The app icon inside the image, or null for NSIS's own.
    icon: ?[]const u8 = null,
    registry: []const install_config.RegistryValue = &.{},
    registry_cleanup: []const install_config.RegistryCleanup = &.{},
    /// The written setup program, absolute.
    output_path: []const u8,
    install_mode: InstallMode = .current_user,
    allow_change_directory: bool = true,
    /// Absolute paths to the license (.txt or .rtf) and the hooks (.nsh).
    license: ?[]const u8 = null,
    hooks: ?[]const u8 = null,
    languages: []const *const Language,
    desktop_shortcut: bool = true,
    run_after_finish: bool = true,
    /// Null when the package ships no WebView2 layer or the manifest says
    /// `skip`.
    webview2: ?WebView2 = null,
    /// The parsed Windows sign command (parseSignCommand), run by
    /// makensis on the installer and the uninstaller.
    sign_command: ?[]const []const u8 = null,

    pub const WebView2 = struct {
        min_version: ?[]const u8 = null,
    };
};

/// Under the uninstall key, beside the standard values: the shortcuts the
/// installer wrote and the Start menu folder the user chose, for the
/// uninstaller and the next installer. The earlier setup program wrote
/// `NativeSdkShortcut` too.
pub const value_shortcut = "NativeSdkShortcut";
pub const value_desktop_shortcut = "NativeSdkDesktopShortcut";
pub const value_start_menu_folder = "NativeSdkStartMenuFolder";
/// The image's launcher, extracted to the plugins folder before anything
/// is installed, so the installer asks this version's helper.
const helper = "$PLUGINSDIR\\native-setup-helper.exe";
const image_manifest = "$PLUGINSDIR\\native-image.files";
/// Where `--installer-helper set-aside` lists the programs holding files.
const in_use_list = "$PLUGINSDIR\\native-in-use.txt";
const manifest_suffix = ".files";

/// Files an install folder can hold besides the launcher, the image
/// folders and the uninstaller: the switch journal and update result
/// (switch.zig), the copies an elevated update makes (machine.zig), the
/// earlier setup program's archive, and a launcher an update moved aside.
const transient_files = [_][]const u8{ ".native-switch", ".native-update-result", ".native-update-feed.json", ".native-update.zip", ".native-setup.zip", ".native-write-probe" };
const parked_backup = ".native-switch-prev";
const image_folders = [_][]const u8{ "app.next", "app.prev", parked_backup, "app" };

pub const ScriptError = error{InvalidInstallerPath} || std.Io.Writer.Error;

/// Writes the NSIS script for `script`. Paths the compiler reads (the
/// image, icon, license, hooks and output) must pass `checkCompilePath`.
pub fn write(w: *std.Io.Writer, script: Script) ScriptError!void {
    try checkCompilePath(script.image_dir);
    try checkCompilePath(script.output_path);
    for (script.image) |entry| try checkCompilePath(entry.path);
    if (script.license) |path| try checkCompilePath(path);
    if (script.hooks) |path| try checkCompilePath(path);
    const sep: u8 = if (script.host == .windows) '\\' else '/';
    var key_buffer: [512]u8 = undefined;
    const key = install_config.uninstallKey(&key_buffer, script.bundle_id) catch return error.InvalidInstallerPath;
    const machine_capable = script.install_mode != .current_user;
    const user_capable = script.install_mode != .per_machine;

    try w.print("; The {s} {s} installer, generated by `native package --installer`.\n", .{ script.display_name, script.version });
    try w.writeAll("; Configure it with the manifest's \"installer\" object; changes here are lost.\n");
    try w.writeAll("Unicode true\nManifestDPIAware true\nSetCompressor /SOLID lzma\n");
    switch (script.install_mode) {
        .current_user => try w.writeAll("RequestExecutionLevel user\n"),
        .per_machine => try w.writeAll("RequestExecutionLevel admin\n"),
        // MultiUser.nsh requests the highest level the user has.
        .both => {},
    }
    try w.writeAll("Name ");
    try writeQuoted(w, script.display_name);
    try w.writeByte(' ');
    try writeQuotedDoubledAmpersands(w, script.display_name);
    try w.writeAll("\nOutFile ");
    try writeCompilePath(w, script.output_path);
    try w.writeAll("\nBrandingText ");
    try writeQuoted2(w, script.display_name, " ", script.version);
    try w.writeByte('\n');
    if (script.sign_command) |words| {
        // makensis signs the installer and the uninstaller it embeds; a
        // command that does not exit 0 stops the build.
        try w.writeAll("!finalize ");
        try writeFinalizeCommand(w, words, script.host);
        try w.writeAll(" = 0\n!uninstfinalize ");
        try writeFinalizeCommand(w, words, script.host);
        try w.writeAll(" = 0\n");
    }

    try w.writeAll("\n!include LogicLib.nsh\n!include WinCore.nsh\n!include x64.nsh\n!include FileFunc.nsh\n");
    if (script.webview2) |webview2| if (webview2.min_version != null) try w.writeAll("!include WordFunc.nsh\n");
    if (script.install_mode == .both) {
        try w.writeAll("!define MULTIUSER_EXECUTIONLEVEL Highest\n!define MULTIUSER_MUI\n!define MULTIUSER_INSTALLMODE_COMMANDLINE\n");
        try w.writeAll("!define MULTIUSER_INSTALLMODE_DEFAULT_REGISTRY_KEY ");
        try writeQuoted(w, key);
        try w.writeAll("\n!define MULTIUSER_INSTALLMODE_DEFAULT_REGISTRY_VALUENAME \"InstallLocation\"\n");
        try w.writeAll("!define MULTIUSER_INSTALLMODE_FUNCTION NativeInstallModeChanged\n!define MULTIUSER_NOUNINSTALL\n!include MultiUser.nsh\n");
    }
    try w.writeAll("!include MUI2.nsh\n");
    if (script.hooks) |hooks| {
        try w.writeAll("!include ");
        try writeCompilePath(w, hooks);
        try w.writeByte('\n');
    }

    try w.writeAll("\nVar NativeScope\nVar NativeCommandLineDir\nVar NativeStartMenuFolder\n\n");
    if (script.icon) |icon| {
        try w.writeAll("!define MUI_ICON ");
        try writeImagePath(w, script, icon, sep);
        try w.writeAll("\n!define MUI_UNICON ");
        try writeImagePath(w, script, icon, sep);
        try w.writeByte('\n');
    }
    try w.writeAll("!define MUI_ABORTWARNING\n");

    // Pages.
    try w.writeAll("!insertmacro MUI_PAGE_WELCOME\n");
    if (script.license) |license| {
        try w.writeAll("!insertmacro MUI_PAGE_LICENSE ");
        try writeCompilePath(w, license);
        try w.writeByte('\n');
    }
    if (script.install_mode == .both) try w.writeAll("!insertmacro MULTIUSER_PAGE_INSTALLMODE\n");
    if (script.allow_change_directory) try w.writeAll("!define MUI_PAGE_CUSTOMFUNCTION_LEAVE NativeDirectoryLeave\n!insertmacro MUI_PAGE_DIRECTORY\n");
    try w.writeAll("!define MUI_STARTMENUPAGE_REGISTRY_ROOT SHCTX\n!define MUI_STARTMENUPAGE_REGISTRY_KEY ");
    try writeQuoted(w, key);
    try w.print("\n!define MUI_STARTMENUPAGE_REGISTRY_VALUENAME \"{s}\"\n!define MUI_STARTMENUPAGE_DEFAULTFOLDER ", .{value_start_menu_folder});
    try writeQuoted(w, script.folder_name);
    try w.writeAll("\n!insertmacro MUI_PAGE_STARTMENU Application $NativeStartMenuFolder\n!insertmacro MUI_PAGE_INSTFILES\n");
    try w.writeAll("!define MUI_FINISHPAGE_RUN\n!define MUI_FINISHPAGE_RUN_FUNCTION NativeRunApp\n");
    if (!script.run_after_finish) try w.writeAll("!define MUI_FINISHPAGE_RUN_NOTCHECKED\n");
    try w.writeAll("!define MUI_FINISHPAGE_SHOWREADME\n!define MUI_FINISHPAGE_SHOWREADME_TEXT \"$(native_desktop_shortcut)\"\n!define MUI_FINISHPAGE_SHOWREADME_FUNCTION NativeCreateDesktopShortcut\n");
    if (!script.desktop_shortcut) try w.writeAll("!define MUI_FINISHPAGE_SHOWREADME_NOTCHECKED\n");
    try w.writeAll("!insertmacro MUI_PAGE_FINISH\n!insertmacro MUI_UNPAGE_CONFIRM\n!insertmacro MUI_UNPAGE_INSTFILES\n\n");

    // Languages: the first is the fallback.
    for (script.languages) |language| try w.print("!insertmacro MUI_LANGUAGE \"{s}\"\n", .{language.nsis_name});
    inline for (@typeInfo(Strings).@"struct".fields) |field| {
        for (script.languages) |language| {
            try w.print("LangString native_{s} ${{{s}}} \"{s}\"\n", .{ field.name, language.lang_id, @field(language.strings, field.name) });
        }
    }

    // The setup program's file properties, in the fallback language.
    if (productVersion(script.version)) |parts| {
        try w.print("\nVIProductVersion \"{d}.{d}.{d}.0\"\n", .{ parts[0], parts[1], parts[2] });
        const lang = script.languages[0].lang_id;
        try w.print("VIAddVersionKey /LANG=${{{s}}} \"ProductName\" ", .{lang});
        try writeQuoted(w, script.display_name);
        try w.print("\nVIAddVersionKey /LANG=${{{s}}} \"ProductVersion\" ", .{lang});
        try writeQuoted(w, script.version);
        try w.print("\nVIAddVersionKey /LANG=${{{s}}} \"FileVersion\" ", .{lang});
        try writeQuoted(w, script.version);
        try w.print("\nVIAddVersionKey /LANG=${{{s}}} \"FileDescription\" ", .{lang});
        try writeQuoted2(w, script.display_name, " ", "Setup");
        try w.print("\nVIAddVersionKey /LANG=${{{s}}} \"CompanyName\" ", .{lang});
        try writeQuoted(w, script.publisher);
        try w.print("\nVIAddVersionKey /LANG=${{{s}}} \"LegalCopyright\" \"\"\n", .{lang});
    }
    // Extracted in .onInit, so it sits at the front of the solid block.
    try w.writeAll("\nReserveFile ");
    try writeImagePath(w, script, launcher_file_in_image, sep);
    try w.print("\nReserveFile \"{s}" ++ manifest_suffix ++ "\"\nReserveFile /plugin UserInfo.dll\n", .{script.output_path});

    // .onInit: architecture, scope, default folder, helper.
    try w.writeAll("\nFunction .onInit\n  StrCpy $NativeCommandLineDir $INSTDIR\n  SetRegView 64\n");
    switch (script.arch) {
        .x86_64 => try w.writeAll("  ${IfNot} ${IsNativeAMD64}\n  ${AndIfNot} ${IsNativeARM64}\n"),
        .aarch64 => try w.writeAll("  ${IfNot} ${IsNativeARM64}\n"),
    }
    try w.writeAll("    MessageBox MB_OK|MB_ICONSTOP \"$(native_wrong_arch)\" /SD IDOK\n    SetErrorLevel 1\n    Quit\n  ${EndIf}\n");
    try w.writeAll("  InitPluginsDir\n  File \"/oname=" ++ helper ++ "\" ");
    try writeImagePath(w, script, launcher_file_in_image, sep);
    try w.print("\n  File \"/oname=" ++ image_manifest ++ "\" \"{s}" ++ manifest_suffix ++ "\"\n", .{script.output_path});
    switch (script.install_mode) {
        .current_user => try w.writeAll("  SetShellVarContext current\n  StrCpy $NativeScope user\n  Call NativeDefaultDirectory\n"),
        .per_machine => try w.writeAll(
            \\  UserInfo::GetAccountType
            \\  Pop $0
            \\  ${If} $0 != "Admin"
            \\    MessageBox MB_OK|MB_ICONSTOP "$(native_admin_required)" /SD IDOK
            \\    SetErrorLevel 1
            \\    Quit
            \\  ${EndIf}
            \\  SetShellVarContext all
            \\  StrCpy $NativeScope machine
            \\  Call NativeDefaultDirectory
            \\
        ),
        .both => try w.writeAll("  !insertmacro MULTIUSER_INIT\n"),
    }
    try w.writeAll("FunctionEnd\n");

    if (script.install_mode == .both) try w.writeAll(
        \\
        \\Function NativeInstallModeChanged
        \\  ${If} $MultiUser.InstallMode == "AllUsers"
        \\    StrCpy $NativeScope machine
        \\  ${Else}
        \\    StrCpy $NativeScope user
        \\  ${EndIf}
        \\  Call NativeDefaultDirectory
        \\FunctionEnd
        \\
    );

    // The folder /D= named, else the installation's own, else the default.
    try w.writeAll("\nFunction NativeDefaultDirectory\n  ${If} $NativeCommandLineDir != \"\"\n    StrCpy $INSTDIR $NativeCommandLineDir\n    Return\n  ${EndIf}\n  ReadRegStr $0 SHCTX ");
    try writeQuoted(w, key);
    // Offer an interrupted installation's folder again. NativeCheckFolder
    // still checks its contents before anything is replaced.
    try w.writeAll(" \"InstallLocation\"\n  ${If} $0 != \"\"\n  ${AndIf} ${FileExists} \"$0\\app\\*.*\"\n    StrCpy $INSTDIR $0\n    Return\n  ${EndIf}\n");
    if (machine_capable and user_capable) {
        try w.writeAll("  ${If} $NativeScope == machine\n    StrCpy $INSTDIR ");
        try writeQuoted2Raw(w, "$PROGRAMFILES64\\", script.folder_name);
        try w.writeAll("\n  ${Else}\n    StrCpy $INSTDIR ");
        try writeQuoted2Raw(w, "$LOCALAPPDATA\\Programs\\", script.folder_name);
        try w.writeAll("\n  ${EndIf}\n");
    } else if (machine_capable) {
        try w.writeAll("  StrCpy $INSTDIR ");
        try writeQuoted2Raw(w, "$PROGRAMFILES64\\", script.folder_name);
        try w.writeByte('\n');
    } else {
        try w.writeAll("  StrCpy $INSTDIR ");
        try writeQuoted2Raw(w, "$LOCALAPPDATA\\Programs\\", script.folder_name);
        try w.writeByte('\n');
    }
    try w.writeAll("FunctionEnd\n");

    if (script.allow_change_directory) try w.writeAll(
        \\
        \\Function NativeDirectoryLeave
        \\  Call NativeCheckFolder
        \\  Pop $0
        \\  ${If} $0 != ""
        \\    MessageBox MB_OK|MB_ICONEXCLAMATION $0
        \\    Abort
        \\  ${EndIf}
        \\FunctionEnd
        \\
    );

    // DirState loses the distinction between end of enumeration and a
    // failed FindNext. Capture each Win32 error with ?e before cleanup.
    // Only a missing or empty folder can bypass the owner helper.
    try w.writeAll(
        \\
        \\Function NativeCheckFolder
        \\  StrLen $0 $INSTDIR
        \\  ${If} $0 <= 3
        \\    Push "$(native_folder_is_root)"
        \\    Return
        \\  ${EndIf}
        \\  StrCpy $0 $INSTDIR
        \\  System::Call 'kernel32::GetFileAttributesW(w r0) i.r0 ?e'
        \\  Pop $1
        \\  ${If} $0 == ${INVALID_FILE_ATTRIBUTES}
        \\    StrCmp $1 ${ERROR_FILE_NOT_FOUND} folder_ready
        \\    StrCmp $1 ${ERROR_PATH_NOT_FOUND} folder_ready
        \\    Push "$(native_folder_query_failed)"
        \\    Return
        \\  ${EndIf}
        \\  ${IfNot} $0 & ${FILE_ATTRIBUTE_DIRECTORY}
        \\    StrCpy $1 267 ; ERROR_DIRECTORY
        \\    Push "$(native_folder_unreadable)"
        \\    Return
        \\  ${EndIf}
        \\  ; The search pattern must fit including the trailing \*.
        \\  StrLen $0 $INSTDIR
        \\  IntOp $0 $0 + 2
        \\  ${If} $0 >= ${NSIS_MAX_STRLEN}
        \\    StrCpy $1 ${ERROR_FILENAME_EXCED_RANGE}
        \\    Push "$(native_folder_unreadable)"
        \\    Return
        \\  ${EndIf}
        \\  ; WIN32_FIND_DATAW, with cFileName immediately before cAlternateFileName.
        \\  System::Call '*(i,l,l,l,i,i,i,i,&w260,&w14) p.r2'
        \\  ${If} $2 == 0
        \\    StrCpy $1 ${ERROR_NOT_ENOUGH_MEMORY}
        \\    Push "$(native_folder_unreadable)"
        \\    Return
        \\  ${EndIf}
        \\  StrCpy $0 "$INSTDIR\*"
        \\  System::Call 'kernel32::FindFirstFileW(w r0, p r2) p.r3 ?e'
        \\  Pop $1
        \\  ${If} $3 == ${INVALID_HANDLE_VALUE}
        \\    System::Free $2
        \\    StrCmp $1 ${ERROR_FILE_NOT_FOUND} folder_ready
        \\    Push "$(native_folder_unreadable)"
        \\    Return
        \\  ${EndIf}
        \\  ${Do}
        \\    System::Call '*$2(i,l,l,l,i,i,i,i,&w260 .r4)'
        \\    ${If} $4 != "."
        \\    ${AndIf} $4 != ".."
        \\      StrCpy $0 1
        \\      ${ExitDo}
        \\    ${EndIf}
        \\    System::Call 'kernel32::FindNextFileW(p r3, p r2) i.r0 ?e'
        \\    Pop $1
        \\  ${LoopWhile} $0 != 0
        \\  System::Call 'kernel32::FindClose(p r3)'
        \\  System::Free $2
        \\  ${If} $0 != 0
        \\    ClearErrors
        \\
    );
    try w.writeAll("    ExecWait '\"" ++ helper ++ "\" --installer-helper owner \"$INSTDIR\" \"");
    try writeEscaped(w, script.bundle_id);
    try w.writeAll("\" \"" ++ image_manifest ++ "\"' $0\n");
    try w.writeAll(
        \\    ${If} ${Errors}
        \\      Push "$(native_folder_check_start_failed)"
        \\      Return
        \\    ${ElseIf} $0 == 1
        \\      Push "$(native_folder_holds_other)"
        \\      Return
        \\    ${ElseIf} $0 != 0
        \\      Push "$(native_folder_check_failed)"
        \\      Return
        \\    ${EndIf}
        \\  ${ElseIf} $1 != ${ERROR_NO_MORE_FILES}
        \\    Push "$(native_folder_unreadable)"
        \\    Return
        \\  ${EndIf}
        \\folder_ready:
        \\
    );
    if (user_capable) try w.writeAll(
        \\  ${If} $NativeScope == user
        \\    Call NativeProbeWritable
        \\    Pop $0
        \\    ${If} $0 != 1
        \\      Push "$(native_folder_not_writable)"
        \\      Return
        \\    ${EndIf}
        \\  ${EndIf}
        \\
    );
    try w.writeAll("  Push \"\"\nFunctionEnd\n");

    // An installation for the current user never elevates, so a folder it
    // cannot create folders in is refused before anything is copied: the
    // folder itself, or the nearest one that exists above it.
    if (user_capable) try w.writeAll(
        \\
        \\Function NativeProbeWritable
        \\  StrCpy $1 $INSTDIR
        \\  ${DoUntil} ${FileExists} "$1\*.*"
        \\    ${GetParent} $1 $2
        \\    ${If} $2 == ""
        \\    ${OrIf} $2 == $1
        \\      Push 0
        \\      Return
        \\    ${EndIf}
        \\    StrCpy $1 $2
        \\  ${Loop}
        \\  ClearErrors
        \\  CreateDirectory "$1\.native-write-probe"
        \\  ${If} ${Errors}
        \\    Push 0
        \\    Return
        \\  ${EndIf}
        \\  RMDir "$1\.native-write-probe"
        \\  Push 1
        \\FunctionEnd
        \\
    );

    // Waits until the app no longer runs from $INSTDIR: with the user's
    // consent the helper closes it, politely and then by force; never
    // when silent, which exits with code 2. A helper that cannot start
    // checks nothing, as before it existed.
    try w.writeAll(
        \\
        \\!macro NATIVE_WAIT_UNTIL_CLOSED
        \\  StrCpy $R2 0
        \\  ${Do}
        \\    ClearErrors
        \\    ExecWait '"
    ++ helper ++
        \\" --installer-helper running "$INSTDIR"' $0
        \\    ${If} ${Errors}
        \\    ${OrIf} $0 != 1
        \\      Return
        \\    ${EndIf}
        \\    ${If} ${Silent}
        \\      SetErrorLevel 2
        \\      Quit
        \\    ${EndIf}
        \\    ${If} $R2 == 0
        \\      MessageBox MB_OKCANCEL|MB_ICONEXCLAMATION "$(native_running)" IDOK native_running_close
        \\    ${Else}
        \\      MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "$(native_running_close_failed)" IDRETRY native_running_close
        \\    ${EndIf}
        \\    SetErrorLevel 3
        \\    Abort
        \\    native_running_close:
        \\    StrCpy $R2 1
        \\    ExecWait '"
    ++ helper ++
        \\" --installer-helper close "$INSTDIR"'
        \\  ${Loop}
        \\!macroend
        \\
        \\Function NativeWaitUntilClosed
        \\  !insertmacro NATIVE_WAIT_UNTIL_CLOSED
        \\FunctionEnd
        \\
        \\Function un.NativeWaitUntilClosed
        \\  !insertmacro NATIVE_WAIT_UNTIL_CLOSED
        \\FunctionEnd
        \\
    );
    try writeSetAside(w, script, false);
    try writeSetAside(w, script, true);

    // Shortcuts: the helper writes them with the app's AppUserModelID; a
    // plain NSIS shortcut if it cannot.
    try w.writeAll("\nFunction NativeWriteShortcut\n  ExecWait '\"" ++ helper ++ "\" --installer-helper shortcut \"$INSTDIR\" \"$R0\"' $0\n  ${If} $0 != 0\n    CreateShortcut \"$R0\" ");
    try writeLauncherPath(w, script);
    try w.writeAll(" \"\" ");
    try writeDisplayIcon(w, script);
    try w.writeAll(" 0\n  ${EndIf}\nFunctionEnd\n");
    try w.writeAll("\nFunction NativeCreateDesktopShortcut\n  Push $R0\n  StrCpy $R0 \"$DESKTOP\\");
    try writeEscaped(w, script.folder_name);
    try w.writeAll(".lnk\"\n  Call NativeWriteShortcut\n  WriteRegStr SHCTX ");
    try writeQuoted(w, key);
    try w.print(" \"{s}\" $R0\n  Pop $R0\nFunctionEnd\n", .{value_desktop_shortcut});

    // The installer may run elevated; the helper starts the app as the
    // signed-in user.
    try w.writeAll("\nFunction NativeRunApp\n  ExecWait '\"" ++ helper ++ "\" --installer-helper run-as-user \"$INSTDIR\"'\nFunctionEnd\n");

    if (script.webview2) |webview2| try writeWebView2(w, webview2);

    try writeInstallSection(w, script, key, sep, machine_capable);
    try writeUninstaller(w, script, key);
}

fn writeWebView2(w: *std.Io.Writer, webview2: Script.WebView2) !void {
    try w.writeAll("\nFunction NativeEnsureWebView2\n  ReadRegStr $0 HKLM32 \"" ++ webview2_client_key ++ "\" \"pv\"\n");
    try w.writeAll("  ${If} $0 == \"\"\n  ${OrIf} $0 == \"0.0.0.0\"\n    ReadRegStr $0 HKCU \"" ++ webview2_client_key ++ "\" \"pv\"\n  ${EndIf}\n");
    try w.writeAll("  ${If} $0 == \"\"\n  ${OrIf} $0 == \"0.0.0.0\"\n    Call NativeInstallWebView2\n    Return\n  ${EndIf}\n");
    if (webview2.min_version) |minimum| {
        try w.writeAll("  ${VersionCompare} ");
        try writeQuoted(w, minimum);
        try w.writeAll(" $0 $1\n  ${If} $1 == 1\n    Call NativeUpdateWebView2\n  ${EndIf}\n");
    }
    try w.writeAll("FunctionEnd\n");
    // NSIS's own download plugin speaks no HTTPS; the helper downloads.
    try w.writeAll(
        \\
        \\Function NativeInstallWebView2
        \\  DetailPrint "$(native_webview2_installing)"
        \\  ExecWait '"
    ++ helper ++
        \\" --installer-helper webview2-bootstrapper "$PLUGINSDIR\MicrosoftEdgeWebview2Setup.exe"' $0
        \\  ${If} $0 == 0
        \\    ExecWait '"$PLUGINSDIR\MicrosoftEdgeWebview2Setup.exe" /silent /install' $0
        \\  ${EndIf}
        \\  ${If} $0 != 0
        \\    MessageBox MB_OK|MB_ICONSTOP "$(native_webview2_failed)" /SD IDOK
        \\    SetErrorLevel 1
        \\    Abort
        \\  ${EndIf}
        \\FunctionEnd
        \\
    );
    // Below the minimum: EdgeUpdate updates the installed runtime, as in
    // Tauri's installer; the bootstrapper when there is no EdgeUpdate.
    if (webview2.min_version != null) try w.writeAll(
        \\
        \\Function NativeUpdateWebView2
        \\  ReadRegStr $1 HKLM32 "SOFTWARE\Microsoft\EdgeUpdate" "path"
        \\  StrCpy $2 true
        \\  ${If} $1 == ""
        \\    ReadRegStr $1 HKCU "SOFTWARE\Microsoft\EdgeUpdate" "path"
        \\    StrCpy $2 false
        \\  ${EndIf}
        \\  ${If} $1 == ""
        \\    Call NativeInstallWebView2
        \\    Return
        \\  ${EndIf}
        \\  DetailPrint "$(native_webview2_installing)"
        \\  ExecWait '"$1" /install appguid=
    ++ webview2_app_guid ++
        \\&needsadmin=$2' $0
        \\  ${If} $0 != 0
        \\    MessageBox MB_OK|MB_ICONEXCLAMATION "$(native_webview2_update_failed)" /SD IDOK
        \\  ${EndIf}
        \\FunctionEnd
        \\
    );
}

/// NativeSetAside (un.NativeSetAside for the uninstaller): the helper
/// moves the image folders and the launcher into .native-old, all or
/// nothing. While a program holds a file, Retry/Cancel lists the programs
/// Restart Manager names, with the installed version untouched; a silent
/// run exits with code 4. A helper that cannot start, or an installed
/// launcher too old to know the verb (exit 3: an update may have gone back
/// to one), removes the folders as before the helper did.
fn writeSetAside(w: *std.Io.Writer, script: Script, uninstall: bool) !void {
    try w.writeAll(if (uninstall) "\nFunction un.NativeSetAside\n" else "\nFunction NativeSetAside\n");
    try w.writeAll("  ${Do}\n    Delete \"" ++ in_use_list ++ "\"\n    ClearErrors\n    ExecWait '\"" ++ helper ++ "\" --installer-helper set-aside \"$INSTDIR\" \"");
    try writeEscaped(w, script.name);
    try w.writeAll(".exe\" \"" ++ in_use_list ++ "\"' $0\n    ${If} ${Errors}\n    ${OrIf} $0 == 3\n");
    for (image_folders) |folder| try w.print("      RMDir /r \"$INSTDIR\\{s}\"\n", .{folder});
    if (!uninstall) try w.writeAll(
        \\      ${If} ${FileExists} "$INSTDIR\app\*.*"
        \\      ${OrIf} ${FileExists} "$INSTDIR\app.next\*.*"
        \\      ${OrIf} ${FileExists} "$INSTDIR\app.prev\*.*"
        \\      ${OrIf} ${FileExists} "$INSTDIR\.native-switch-prev\*.*"
        \\        MessageBox MB_OK|MB_ICONSTOP "$(native_remove_failed)" /SD IDOK
        \\        SetErrorLevel 1
        \\        Abort
        \\      ${EndIf}
        \\
    );
    try w.writeAll(
        \\      Return
        \\    ${EndIf}
        \\    ${If} $0 == 0
        \\      Return
        \\    ${EndIf}
        \\    ${If} $0 != 1
        \\      MessageBox MB_OK|MB_ICONSTOP "$(native_remove_failed)" /SD IDOK
        \\      SetErrorLevel 1
        \\      Abort
        \\    ${EndIf}
        \\    ${If} ${Silent}
        \\      SetErrorLevel 4
        \\      Quit
        \\    ${EndIf}
        \\    StrCpy $R1 ""
        \\    ClearErrors
        \\    FileOpen $1 "
    ++ in_use_list ++
        \\" r
        \\    ${IfNot} ${Errors}
        \\      ${Do}
        \\        ClearErrors
        \\        FileReadUTF16LE $1 $2
        \\        ${If} ${Errors}
        \\          ${ExitDo}
        \\        ${EndIf}
        \\        StrCpy $R1 "$R1$2"
        \\      ${Loop}
        \\      FileClose $1
        \\    ${EndIf}
        \\    ${If} $R1 == ""
        \\      MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "$(native_files_in_use_unknown)" IDRETRY native_in_use_retry
        \\    ${Else}
        \\      MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "$(native_files_in_use)" IDRETRY native_in_use_retry
        \\    ${EndIf}
        \\    SetErrorLevel 3
        \\    Abort
        \\    native_in_use_retry:
        \\  ${Loop}
        \\FunctionEnd
        \\
    );
}

fn writeInstallSection(w: *std.Io.Writer, script: Script, key: []const u8, sep: u8, machine_capable: bool) !void {
    try w.writeAll("\nSection \"-Install\"\n");
    if (machine_capable) {
        // The user's own copy would shadow an installation for all users:
        // its HKCU classes win over HKLM's.
        try w.writeAll("  ${If} $NativeScope == machine\n    ReadRegStr $0 HKCU ");
        try writeQuoted(w, key);
        try w.writeAll(" \"DisplayName\"\n    ${If} $0 != \"\"\n      MessageBox MB_OK|MB_ICONSTOP \"$(native_user_install_exists)\" /SD IDOK\n      SetErrorLevel 1\n      Abort\n    ${EndIf}\n  ${EndIf}\n");
    }
    try w.writeAll(
        \\  Call NativeCheckFolder
        \\  Pop $0
        \\  ${If} $0 != ""
        \\    MessageBox MB_OK|MB_ICONSTOP $0 /SD IDOK
        \\    SetErrorLevel 1
        \\    Abort
        \\  ${EndIf}
        \\  Call NativeWaitUntilClosed
        \\
    );
    if (script.webview2 != null) try w.writeAll("  Call NativeEnsureWebView2\n");
    if (script.hooks != null) try writeHook(w, "PREINSTALL");

    // A fresh image: the installed version, a staged one, the previous
    // one and the launcher move aside first, all or nothing.
    try w.writeAll("  SetOutPath \"$INSTDIR\"\n  Call NativeSetAside\n");
    try writeTransientDeletes(w, script);

    // The image, one SetOutPath per folder. The install configuration goes
    // first: it marks the folder as this app's (`--installer-helper owner`),
    // so an install that stops partway leaves a folder the next one takes.
    var current: ?[]const u8 = null;
    for (script.image) |entry| {
        if (isInstallConfig(entry)) try writeImageEntry(w, script, entry, &current, sep);
    }
    for (script.image) |entry| {
        if (!isInstallConfig(entry)) try writeImageEntry(w, script, entry, &current, sep);
    }
    try w.writeAll("  SetOutPath \"$INSTDIR\"\n  File \"/oname=");
    try writeEscaped(w, script.name);
    try w.writeAll(".exe\" ");
    try writeImagePath(w, script, launcher_file_in_image, sep);
    try w.writeAll("\n  WriteUninstaller \"$INSTDIR\\uninstall.exe\"\n");

    // Settings > Apps.
    try writeRegString(w, key, "DisplayName", script.display_name);
    try writeRegString(w, key, "DisplayVersion", script.version);
    // An installation over an earlier version keeps the entry, so a
    // version without a publisher removes the one an earlier one wrote.
    if (script.publisher.len > 0) {
        try writeRegString(w, key, "Publisher", script.publisher);
    } else {
        try w.writeAll("  DeleteRegValue SHCTX ");
        try writeQuoted(w, key);
        try w.writeAll(" \"Publisher\"\n");
    }
    try w.writeAll("  WriteRegStr SHCTX ");
    try writeQuoted(w, key);
    try w.writeAll(" \"DisplayIcon\" ");
    try writeDisplayIcon(w, script);
    try w.writeAll("\n  WriteRegStr SHCTX ");
    try writeQuoted(w, key);
    try w.writeAll(" \"InstallLocation\" \"$INSTDIR\"\n  WriteRegStr SHCTX ");
    try writeQuoted(w, key);
    try w.writeAll(" \"UninstallString\" '\"$INSTDIR\\uninstall.exe\"'\n  WriteRegStr SHCTX ");
    try writeQuoted(w, key);
    try w.writeAll(" \"QuietUninstallString\" '\"$INSTDIR\\uninstall.exe\" /S'\n");
    for ([_][]const u8{ "NoModify", "NoRepair" }) |name| {
        try w.writeAll("  WriteRegDWORD SHCTX ");
        try writeQuoted(w, key);
        try w.print(" \"{s}\" 1\n", .{name});
    }
    try w.writeAll("  WriteRegDWORD SHCTX ");
    try writeQuoted(w, key);
    try w.print(" \"EstimatedSize\" {d}\n", .{estimatedSizeKiB(script.image)});

    // The app's file associations and URL schemes, through the launcher.
    for (script.registry) |entry| {
        try w.writeAll("  WriteRegStr SHCTX ");
        try writeQuoted(w, entry.key);
        try w.writeByte(' ');
        try writeQuoted(w, entry.name);
        try w.writeByte(' ');
        try writeRegistryValue(w, entry.value, script.name);
        try w.writeByte('\n');
    }
    if (script.registry.len > 0) try w.writeAll(change_notify);

    // The Start menu shortcut, and the one an earlier install left
    // elsewhere.
    try w.writeAll("  ReadRegStr $R1 SHCTX ");
    try writeQuoted(w, key);
    try w.print(" \"{s}\"\n  StrCpy $R0 \"\"\n  !insertmacro MUI_STARTMENU_WRITE_BEGIN Application\n    CreateDirectory \"$SMPROGRAMS\\$NativeStartMenuFolder\"\n    StrCpy $R0 \"$SMPROGRAMS\\$NativeStartMenuFolder\\", .{value_shortcut});
    try writeEscaped(w, script.folder_name);
    try w.writeAll(".lnk\"\n    Call NativeWriteShortcut\n  !insertmacro MUI_STARTMENU_WRITE_END\n  ${If} $R1 != \"\"\n  ${AndIf} $R1 != $R0\n    Delete $R1\n  ${EndIf}\n  ${If} $R0 != \"\"\n    WriteRegStr SHCTX ");
    try writeQuoted(w, key);
    try w.print(" \"{s}\" $R0\n  ${{Else}}\n    DeleteRegValue SHCTX ", .{value_shortcut});
    try writeQuoted(w, key);
    try w.print(" \"{s}\"\n  ${{EndIf}}\n", .{value_shortcut});
    // The finish page offers the desktop shortcut; a silent install
    // follows the manifest's default.
    if (script.desktop_shortcut) try w.writeAll("  ${If} ${Silent}\n    Call NativeCreateDesktopShortcut\n  ${EndIf}\n");
    if (script.hooks != null) try writeHook(w, "POSTINSTALL");
    try w.writeAll("SectionEnd\n");
}

fn writeUninstaller(w: *std.Io.Writer, script: Script, key: []const u8) !void {
    // An installation is for all users when HKLM records its folder, as
    // the updater decides (windows_install/machine.zig).
    try w.writeAll("\nFunction un.onInit\n  SetRegView 64\n  ReadRegStr $0 HKLM ");
    try writeQuoted(w, key);
    try w.writeAll(
        \\ "InstallLocation"
        \\  ${If} $0 == $INSTDIR
        \\    SetShellVarContext all
        \\    StrCpy $NativeScope machine
        \\    UserInfo::GetAccountType
        \\    Pop $0
        \\    ${If} $0 != "Admin"
        \\      MessageBox MB_OK|MB_ICONSTOP "$(native_uninstall_admin_required)" /SD IDOK
        \\      SetErrorLevel 1
        \\      Quit
        \\    ${EndIf}
        \\  ${Else}
        \\    SetShellVarContext current
        \\    StrCpy $NativeScope user
        \\  ${EndIf}
        \\FunctionEnd
        \\
        \\Section "Uninstall"
        \\  InitPluginsDir
        \\
    );
    // The installed launcher is the helper; a copy runs, so the launcher
    // itself can move aside.
    try w.writeAll("  CopyFiles /SILENT ");
    try writeLauncherPath(w, script);
    try w.writeAll(" \"" ++ helper ++ "\"\n  Call un.NativeWaitUntilClosed\n");
    if (script.hooks != null) try writeHook(w, "PREUNINSTALL");
    // Nothing is removed until the installed version has moved aside: a
    // cancelled uninstall leaves the app as it was.
    try w.writeAll("  Call un.NativeSetAside\n");
    for ([_][]const u8{ value_shortcut, value_desktop_shortcut }) |name| {
        try w.writeAll("  ReadRegStr $0 SHCTX ");
        try writeQuoted(w, key);
        try w.print(" \"{s}\"\n  ${{If}} $0 != \"\"\n    Delete $0\n  ${{EndIf}}\n", .{name});
    }
    try w.writeAll("  ReadRegStr $0 SHCTX ");
    try writeQuoted(w, key);
    try w.print(" \"{s}\"\n  StrCpy $1 $0 1\n  ${{If}} $0 != \"\"\n  ${{AndIf}} $1 != \">\"\n    RMDir \"$SMPROGRAMS\\$0\"\n  ${{EndIf}}\n", .{value_start_menu_folder});

    // The registry values the app registered: whole keys, or a value only
    // while it still names this app (an extension another app has since
    // claimed stays), and its key once nothing is left in it.
    for (script.registry_cleanup) |entry| {
        if (entry.name) |name| {
            const indent = if (entry.if_value != null) "    " else "  ";
            if (entry.if_value) |expected| {
                try w.writeAll("  ReadRegStr $0 SHCTX ");
                try writeQuoted(w, entry.key);
                try w.writeByte(' ');
                try writeQuoted(w, name);
                try w.writeAll("\n  ${If} $0 S== ");
                try writeQuoted(w, expected);
                try w.writeByte('\n');
            }
            try w.writeAll(indent);
            try w.writeAll("DeleteRegValue SHCTX ");
            try writeQuoted(w, entry.key);
            try w.writeByte(' ');
            try writeQuoted(w, name);
            try w.writeByte('\n');
            try w.writeAll(indent);
            try w.writeAll("DeleteRegKey /ifempty SHCTX ");
            try writeQuoted(w, entry.key);
            try w.writeByte('\n');
            if (entry.if_value != null) try w.writeAll("  ${EndIf}\n");
        } else {
            try w.writeAll("  DeleteRegKey SHCTX ");
            try writeQuoted(w, entry.key);
            try w.writeByte('\n');
        }
    }
    if (script.registry_cleanup.len > 0) try w.writeAll(change_notify);
    try w.writeAll("  DeleteRegKey SHCTX ");
    try writeQuoted(w, key);
    try w.writeByte('\n');

    // The installation; whatever else the folder holds stays, and so does
    // the app's data under the user's profile. What is still in use is
    // left under .native-old, said, and scheduled for the next sign-in
    // (or restart, for all users).
    try w.writeAll("  Delete ");
    try writeLauncherPath(w, script);
    try w.writeByte('\n');
    try writeTransientDeletes(w, script);
    // A downgraded launcher may omit the backup from set-aside. Retry
    // transient sharing violations, then hand it to the older helper
    // under the staging name it already cleans up and schedules.
    try w.writeAll(
        \\  StrCpy $R2 8
        \\  ${DoWhile} ${FileExists} "$INSTDIR\.native-switch-prev\*.*"
        \\    ClearErrors
        \\    RMDir /r "$INSTDIR\.native-switch-prev"
        \\    ${IfNot} ${Errors}
        \\      ${ExitDo}
        \\    ${EndIf}
        \\    ${If} $R2 == 0
        \\      Rename "$INSTDIR\.native-switch-prev" "$INSTDIR\.native-old"
        \\      ${ExitDo}
        \\    ${EndIf}
        \\    Sleep 250
        \\    IntOp $R2 $R2 - 1
        \\  ${Loop}
        \\
    );
    // Out of the folder before removing it: it may be the working one.
    try w.writeAll("  Delete \"$INSTDIR\\uninstall.exe\"\n  SetOutPath \"$TEMP\"\n  ClearErrors\n  ExecWait '\"" ++ helper ++ "\" --installer-helper clean-up \"$INSTDIR\" \"");
    try writeEscaped(w, script.bundle_id);
    try w.writeAll(
        \\" "$NativeScope"' $0
        \\  ${If} ${Errors}
        \\    StrCpy $0 0
        \\  ${EndIf}
        \\  ${If} ${FileExists} "$INSTDIR\.native-switch-prev\*.*"
        \\    StrCpy $0 2
        \\  ${ElseIf} $0 != 1
        \\  ${AndIf} ${FileExists} "$INSTDIR\.native-old\*.*"
        \\    StrCpy $0 2
        \\  ${EndIf}
        \\  ${If} $0 == 1
        \\    ${If} $NativeScope == machine
        \\      MessageBox MB_OK|MB_ICONINFORMATION "$(native_uninstall_left_restart)" /SD IDOK
        \\    ${Else}
        \\      MessageBox MB_OK|MB_ICONINFORMATION "$(native_uninstall_left_sign_in)" /SD IDOK
        \\    ${EndIf}
        \\    SetErrorLevel 3010
        \\  ${ElseIf} $0 == 2
        \\    MessageBox MB_OK|MB_ICONINFORMATION "$(native_uninstall_left_manual)" /SD IDOK
        \\    SetErrorLevel 3010
        \\  ${EndIf}
        \\  RMDir "$INSTDIR"
        \\
    );
    if (script.hooks != null) try writeHook(w, "POSTUNINSTALL");
    try w.writeAll("SectionEnd\n");
}

/// SHCNE_ASSOCCHANGED, so Explorer picks up associations at once.
const change_notify = "  System::Call 'shell32::SHChangeNotify(i 0x08000000, i 0, p 0, p 0)'\n";

fn writeHook(w: *std.Io.Writer, comptime name: []const u8) !void {
    try w.writeAll("  !ifmacrodef NATIVE_HOOK_" ++ name ++ "\n    !insertmacro NATIVE_HOOK_" ++ name ++ "\n  !endif\n");
}

fn writeTransientDeletes(w: *std.Io.Writer, script: Script) !void {
    for (transient_files) |name| try w.print("  Delete \"$INSTDIR\\{s}\"\n", .{name});
    try w.writeAll("  Delete \"$INSTDIR\\");
    try writeEscaped(w, script.name);
    try w.writeAll(".exe.old\"\n");
}

fn writeRegString(w: *std.Io.Writer, key: []const u8, name: []const u8, value: []const u8) !void {
    try w.writeAll("  WriteRegStr SHCTX ");
    try writeQuoted(w, key);
    try w.writeByte(' ');
    try writeQuoted(w, name);
    try w.writeByte(' ');
    try writeQuoted(w, value);
    try w.writeByte('\n');
}

fn writeLauncherPath(w: *std.Io.Writer, script: Script) !void {
    try w.writeAll("\"$INSTDIR\\");
    try writeEscaped(w, script.name);
    try w.writeAll(".exe\"");
}

/// The icon Settings > Apps and the fallback shortcut show: the image's
/// icon, or the launcher's.
fn writeDisplayIcon(w: *std.Io.Writer, script: Script) !void {
    if (script.icon) |icon| {
        try w.writeAll("\"$INSTDIR\\app\\");
        try writeEscaped(w, icon);
        try w.writeByte('"');
    } else try writeLauncherPath(w, script);
}

fn isInstallConfig(entry: ImageEntry) bool {
    return entry.kind == .file and std.mem.eql(u8, entry.path, install_config.file_name);
}

/// One image entry: a directory created empty, or a file put in its
/// folder, switching SetOutPath only when the folder changes.
fn writeImageEntry(w: *std.Io.Writer, script: Script, entry: ImageEntry, current: *?[]const u8, sep: u8) !void {
    switch (entry.kind) {
        .directory => {
            try w.writeAll("  CreateDirectory ");
            try writeInstallPath(w, entry.path);
            try w.writeByte('\n');
        },
        .file => {
            const parent = parentOf(entry.path);
            if (current.* == null or !std.mem.eql(u8, current.*.?, parent)) {
                try w.writeAll("  SetOutPath ");
                try writeInstallPath(w, parent);
                try w.writeByte('\n');
                current.* = parent;
            }
            try w.writeAll("  File ");
            try writeImagePath(w, script, entry.path, sep);
            try w.writeByte('\n');
        },
    }
}

/// `"$INSTDIR\app\<relative>"` with backslashes.
fn writeInstallPath(w: *std.Io.Writer, relative: []const u8) !void {
    try w.writeAll("\"$INSTDIR\\app");
    if (relative.len > 0) {
        try w.writeByte('\\');
        for (relative) |byte| {
            switch (byte) {
                '/' => try w.writeByte('\\'),
                else => try writeEscapedByte(w, byte),
            }
        }
    }
    try w.writeByte('"');
}

/// The compiler's path to a file of the image.
fn writeImagePath(w: *std.Io.Writer, script: Script, relative: []const u8, sep: u8) !void {
    try w.writeByte('"');
    try w.writeAll(script.image_dir);
    if (script.image_dir.len > 0 and script.image_dir[script.image_dir.len - 1] != sep) try w.writeByte(sep);
    for (relative) |byte| try w.writeByte(if (byte == '/') sep else byte);
    try w.writeByte('"');
}

fn writeCompilePath(w: *std.Io.Writer, path: []const u8) !void {
    try w.writeByte('"');
    try w.writeAll(path);
    try w.writeByte('"');
}

/// A registry value with `{launcher}` as the installed launcher and
/// `{install}` as the install folder.
fn writeRegistryValue(w: *std.Io.Writer, value: []const u8, name: []const u8) !void {
    try w.writeByte('"');
    var index: usize = 0;
    while (index < value.len) {
        const rest = value[index..];
        if (std.mem.startsWith(u8, rest, install_config.launcher_placeholder)) {
            try w.writeAll("$INSTDIR\\");
            try writeEscaped(w, name);
            try w.writeAll(".exe");
            index += install_config.launcher_placeholder.len;
        } else if (std.mem.startsWith(u8, rest, install_config.install_placeholder)) {
            try w.writeAll("$INSTDIR");
            index += install_config.install_placeholder.len;
        } else {
            try writeEscapedByte(w, value[index]);
            index += 1;
        }
    }
    try w.writeByte('"');
}

/// An NSIS string literal holding `text` as is.
fn writeQuoted(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeByte('"');
    try writeEscaped(w, text);
    try w.writeByte('"');
}

fn writeQuoted2(w: *std.Io.Writer, a: []const u8, b: []const u8, c: []const u8) !void {
    try w.writeByte('"');
    try writeEscaped(w, a);
    try writeEscaped(w, b);
    try writeEscaped(w, c);
    try w.writeByte('"');
}

/// `"<nsis><text>"`: `nsis` is NSIS syntax (variables), `text` literal.
fn writeQuoted2Raw(w: *std.Io.Writer, nsis: []const u8, text: []const u8) !void {
    try w.writeByte('"');
    try w.writeAll(nsis);
    try writeEscaped(w, text);
    try w.writeByte('"');
}

/// The name as a dialog shows it, where `&` marks an access key.
fn writeQuotedDoubledAmpersands(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeByte('"');
    for (text) |byte| {
        if (byte == '&') try w.writeByte('&');
        try writeEscapedByte(w, byte);
    }
    try w.writeByte('"');
}

fn writeEscaped(w: *std.Io.Writer, text: []const u8) !void {
    for (text) |byte| try writeEscapedByte(w, byte);
}

/// NSIS string escapes: `$$` for `$`; `$\"`, `$\'` and `` $\` `` for every
/// quote character, so the text fits a string of any delimiter; `$\r`,
/// `$\n` and `$\t`.
fn writeEscapedByte(w: *std.Io.Writer, byte: u8) !void {
    switch (byte) {
        '$' => try w.writeAll("$$"),
        '\r' => try w.writeAll("$\\r"),
        '\n' => try w.writeAll("$\\n"),
        '\t' => try w.writeAll("$\\t"),
        '"', '\'', '`' => {
            try w.writeAll("$\\");
            try w.writeByte(byte);
        },
        else => try w.writeByte(byte),
    }
}

/// Paths the compiler reads are written verbatim: makensis expands
/// `${...}` and `$%...%` in them and knows no escape for `$` there.
pub fn checkCompilePath(path: []const u8) error{InvalidInstallerPath}!void {
    if (path.len == 0 or path.len > 4096) return error.InvalidInstallerPath;
    for (path) |byte| {
        if (byte < 0x20 or byte == 0x7f or byte == '$' or byte == '"') return error.InvalidInstallerPath;
    }
}

fn parentOf(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "";
    return path[0..slash];
}

fn estimatedSizeKiB(image: []const ImageEntry) u32 {
    var total: u64 = 0;
    for (image) |entry| total +|= entry.size;
    return @intCast(@min((total + 1023) / 1024, std.math.maxInt(u32)));
}

/// `X.Y.Z` as the four-part version Windows file properties carry, when
/// every part fits.
fn productVersion(text: []const u8) ?[3]u16 {
    var parts: [3]u16 = undefined;
    var iterator = std.mem.splitScalar(u8, text, '.');
    for (&parts) |*part| {
        part.* = std.fmt.parseInt(u16, iterator.next() orelse return null, 10) catch return null;
    }
    if (iterator.next() != null) return null;
    return parts;
}

pub const launcher_file_in_image = "native-launcher.exe";

// ---------------------------------------------------------------------------
// The image

/// The same paths the installer copies into app\, without empty folders.
/// NUL cannot appear in a file name, so no quoting or escaping is needed.
pub fn writeImageManifest(w: *std.Io.Writer, image: []const ImageEntry) !void {
    for (image) |entry| {
        if (entry.kind != .file) continue;
        try w.writeAll(entry.path);
        try w.writeByte(0);
    }
}

/// Every file and empty directory of the artifact directory at
/// `image_dir`, sorted, without `install/` (the portable registration
/// script, which an installed app does not use).
pub fn collectImage(allocator: std.mem.Allocator, io: std.Io, image_dir: []const u8) ![]ImageEntry {
    var dir = try std.Io.Dir.cwd().openDir(io, image_dir, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    var entries: std.ArrayList(ImageEntry) = .empty;
    while (try walker.next(io)) |entry| {
        const path = try allocator.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, path, '\\', '/');
        if (std.mem.eql(u8, path, "install") or std.mem.startsWith(u8, path, "install/")) continue;
        switch (entry.kind) {
            .file => try entries.append(allocator, .{ .path = path, .kind = .file, .size = (try dir.statFile(io, entry.path, .{})).size }),
            .directory => try entries.append(allocator, .{ .path = path, .kind = .directory }),
            else => return error.UnsupportedImageEntry,
        }
    }
    std.mem.sort(ImageEntry, entries.items, {}, struct {
        fn lessThan(_: void, a: ImageEntry, b: ImageEntry) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lessThan);
    // Directories that hold anything are created by their files.
    var kept: std.ArrayList(ImageEntry) = .empty;
    for (entries.items, 0..) |entry, index| {
        if (entry.kind == .directory) {
            const next = if (index + 1 < entries.items.len) entries.items[index + 1].path else "";
            if (next.len > entry.path.len and std.mem.startsWith(u8, next, entry.path) and next[entry.path.len] == '/') continue;
        }
        try kept.append(allocator, entry);
    }
    return kept.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// The Windows sign command

pub const SignCommandError = error{InvalidSignCommand} || std.mem.Allocator.Error;

/// Splits the Windows sign command (`signing.windows.command`) into its
/// words: spaces and tabs separate them, double quotes group (and are
/// dropped). Exactly the words run, without a shell, on the app's
/// executables, and makensis runs the same words,
/// each quoted, on the installer and the uninstaller; `%1` is the file.
/// Refuses `$`, `'`, backticks and `%` other than `%1`, which a shell or
/// makensis would read differently from a direct run.
pub fn parseSignCommand(allocator: std.mem.Allocator, text: []const u8) SignCommandError![]const []const u8 {
    if (text.len == 0 or text.len > 2048) return error.InvalidSignCommand;
    var words: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (words.items) |word| allocator.free(word);
        words.deinit(allocator);
    }
    var word: std.ArrayList(u8) = .empty;
    defer word.deinit(allocator);
    var in_word = false;
    var quoted = false;
    var has_file = false;
    var index: usize = 0;
    while (index < text.len) : (index += 1) {
        const byte = text[index];
        if (byte < 0x20 or byte == 0x7f or byte == '$' or byte == '\'' or byte == '`') {
            if (!(byte == '\t' and !quoted)) return error.InvalidSignCommand;
        }
        if (byte == '%') {
            if (index + 1 >= text.len or text[index + 1] != '1') return error.InvalidSignCommand;
            has_file = true;
        }
        if (byte == '"') {
            quoted = !quoted;
            in_word = true;
            continue;
        }
        if (!quoted and (byte == ' ' or byte == '\t')) {
            if (in_word) {
                try words.append(allocator, try word.toOwnedSlice(allocator));
                in_word = false;
            }
            continue;
        }
        try word.append(allocator, byte);
        in_word = true;
    }
    if (quoted) return error.InvalidSignCommand;
    if (in_word) try words.append(allocator, try word.toOwnedSlice(allocator));
    if (words.items.len == 0 or words.items[0].len == 0 or !has_file) return error.InvalidSignCommand;
    return words.toOwnedSlice(allocator);
}

/// The words with `%1` as `file`, for running the command directly.
pub fn signArgv(allocator: std.mem.Allocator, words: []const []const u8, file: []const u8) ![]const []const u8 {
    const argv = try allocator.alloc([]const u8, words.len);
    for (words, argv) |word, *arg| arg.* = try std.mem.replaceOwned(u8, allocator, word, "%1", file);
    return argv;
}

/// The command makensis hands the system shell (cmd.exe /c, or /bin/sh
/// -c), each word quoted for it, as an NSIS string; makensis replaces
/// `%1`.
fn writeFinalizeCommand(w: *std.Io.Writer, words: []const []const u8, host: Host) !void {
    switch (host) {
        .windows => {
            try w.writeByte('\'');
            for (words, 0..) |word, index| {
                if (index > 0) try w.writeByte(' ');
                try w.writeByte('"');
                try w.writeAll(word);
                // A trailing backslash would escape the closing quote.
                if (word.len > 0 and word[word.len - 1] == '\\') try w.writeByte('\\');
                try w.writeByte('"');
            }
            try w.writeByte('\'');
        },
        .posix => {
            try w.writeByte('"');
            for (words, 0..) |word, index| {
                if (index > 0) try w.writeByte(' ');
                try w.writeByte('\'');
                try w.writeAll(word);
                try w.writeByte('\'');
            }
            try w.writeByte('"');
        },
    }
}

// ---------------------------------------------------------------------------
// makensis

pub const Version = struct {
    major: u32,
    minor: u32,

    pub fn atLeast(self: Version, other: Version) bool {
        return self.major > other.major or (self.major == other.major and self.minor >= other.minor);
    }
};

/// Where makensis is looked for. Tests replace the registry read.
pub const Discovery = struct {
    /// `--makensis <path>`: the only place looked when given.
    explicit: ?[]const u8 = null,
    env_map: ?*const std.process.Environ.Map = null,
    host: Host = Host.current(),
    /// The default value of HKLM\<subkey>, or null. NSIS's own installer
    /// records its folder there (winget installs it wherever the user
    /// chose); only Windows hosts have one.
    readRegistry: *const fn (allocator: std.mem.Allocator, subkey: []const u8) ?[]const u8 = readRegistryDefault,
};

pub const install_hints = "install NSIS 3.08 or later: `winget install NSIS.NSIS` or `choco install nsis` on Windows, `apt install nsis` on Debian and Ubuntu, `brew install makensis` on macOS; or pass --makensis <path>";

/// The places makensis is looked for, in order: `--makensis`; `makensis`
/// on PATH; on Windows the folder NSIS's installer recorded under
/// HKLM\Software\WOW6432Node\NSIS, then HKLM\Software\NSIS; then
/// %ProgramFiles(x86)%\NSIS and %ProgramFiles%\NSIS.
pub fn candidates(allocator: std.mem.Allocator, discovery: Discovery) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    if (discovery.explicit) |path| {
        try list.append(allocator, try allocator.dupe(u8, path));
        return list.toOwnedSlice(allocator);
    }
    const windows = discovery.host == .windows;
    const exe = if (windows) "makensis.exe" else "makensis";
    if (envValue(discovery, "PATH")) |path_value| {
        var dirs = std.mem.tokenizeScalar(u8, path_value, if (windows) ';' else ':');
        while (dirs.next()) |dir| {
            const trimmed = std.mem.trim(u8, dir, "\"");
            if (trimmed.len == 0) continue;
            try list.append(allocator, try joinHost(allocator, discovery.host, trimmed, exe));
        }
    }
    if (windows) {
        for ([_][]const u8{ "Software\\WOW6432Node\\NSIS", "Software\\NSIS" }) |subkey| {
            if (discovery.readRegistry(allocator, subkey)) |folder| {
                if (folder.len > 0) try list.append(allocator, try joinHost(allocator, discovery.host, folder, exe));
            }
        }
        for ([_][]const u8{ "ProgramFiles(x86)", "ProgramFiles" }) |name| {
            if (envValue(discovery, name)) |folder| {
                const nsis = try joinHost(allocator, discovery.host, folder, "NSIS");
                try list.append(allocator, try joinHost(allocator, discovery.host, nsis, exe));
            }
        }
    }
    return list.toOwnedSlice(allocator);
}

fn envValue(discovery: Discovery, name: []const u8) ?[]const u8 {
    const map = discovery.env_map orelse return null;
    if (map.get(name)) |value| return value;
    // Windows spells PATH as Path.
    if (std.mem.eql(u8, name, "PATH")) return map.get("Path");
    return null;
}

fn joinHost(allocator: std.mem.Allocator, host: Host, dir: []const u8, name: []const u8) ![]const u8 {
    const sep: u8 = if (host == .windows) '\\' else '/';
    const trimmed = std.mem.trimEnd(u8, dir, if (host == .windows) "\\/" else "/");
    return std.fmt.allocPrint(allocator, "{s}{c}{s}", .{ trimmed, sep, name });
}

/// The first candidate that is a file, checked to be makensis 3.08 or
/// later. Prints why packaging cannot go on otherwise.
pub fn find(allocator: std.mem.Allocator, io: std.Io, discovery: Discovery) ![]const u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const list = try candidates(arena_state.allocator(), discovery);
    const found = for (list) |path| {
        const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch continue;
        if (stat.kind == .file) break path;
    } else {
        if (discovery.explicit) |path| {
            std.debug.print("error: --makensis {s} is not a file; {s}\n", .{ path, install_hints });
        } else {
            std.debug.print("error: building the Windows installer needs makensis, which was not found; {s}\n", .{install_hints});
        }
        return error.MakensisNotFound;
    };
    const found_version = makensisVersion(allocator, io, found) orelse {
        std.debug.print("error: {s} did not report its version (makensis -VERSION); {s}\n", .{ found, install_hints });
        return error.MakensisVersionUnknown;
    };
    if (!found_version.atLeast(min_version)) {
        std.debug.print("error: {s} is NSIS {d}.{d}; the installer needs 3.08 or later; {s}\n", .{ found, found_version.major, found_version.minor, install_hints });
        return error.MakensisTooOld;
    }
    return allocator.dupe(u8, found);
}

/// `makensis -VERSION`, as `v3.13` or `v3.08-3`.
pub fn makensisVersion(allocator: std.mem.Allocator, io: std.Io, makensis: []const u8) ?Version {
    const result = std.process.run(allocator, io, .{
        .argv = &.{ makensis, "-VERSION" },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return null;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) return null;
    return parseVersion(result.stdout);
}

pub fn parseVersion(output: []const u8) ?Version {
    var text = std.mem.trim(u8, output, " \r\n\t");
    if (text.len > 0 and (text[0] == 'v' or text[0] == 'V')) text = text[1..];
    const dot = std.mem.indexOfScalar(u8, text, '.') orelse return null;
    var minor_end = dot + 1;
    while (minor_end < text.len and std.ascii.isDigit(text[minor_end])) minor_end += 1;
    if (minor_end == dot + 1) return null;
    return .{
        .major = std.fmt.parseInt(u32, text[0..dot], 10) catch return null,
        .minor = std.fmt.parseInt(u32, text[dot + 1 .. minor_end], 10) catch return null,
    };
}

/// Write both inputs beside the setup executable, outside the install
/// image. Keep them for diagnosis if makensis fails. Sign commands run
/// in the project directory.
/// makensis's output goes to this process's stderr: its stdout may be a
/// build runner's protocol pipe.
pub fn compile(allocator: std.mem.Allocator, io: std.Io, makensis: []const u8, script: Script, cwd: []const u8) !void {
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try write(&text.writer, script);
    var manifest: std.Io.Writer.Allocating = .init(allocator);
    defer manifest.deinit();
    try writeImageManifest(&manifest.writer, script.image);

    const script_path = try std.fmt.allocPrint(allocator, "{s}.nsi", .{script.output_path[0 .. script.output_path.len - std.fs.path.extension(script.output_path).len]});
    defer allocator.free(script_path);
    const manifest_path = try std.mem.concat(allocator, u8, &.{ script.output_path, manifest_suffix });
    defer allocator.free(manifest_path);
    const dir = std.Io.Dir.cwd();
    if (std.fs.path.dirname(script_path)) |parent| try dir.createDirPath(io, parent);
    try dir.writeFile(io, .{ .sub_path = script_path, .data = text.written() });
    try dir.writeFile(io, .{ .sub_path = manifest_path, .data = manifest.written() });

    const result = std.process.run(allocator, io, .{
        .argv = &.{ makensis, "-V2", "-INPUTCHARSET", "UTF8", "-NOCD", script_path },
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(4 * 1024 * 1024),
    }) catch |err| {
        std.debug.print("error: could not run {s} ({t})\n", .{ makensis, err });
        return error.MakensisFailed;
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    const ok = result.term == .exited and result.term.exited == 0;
    // -V2 prints warnings on stdout and errors on stderr.
    if (std.mem.trim(u8, result.stdout, " \r\n").len > 0) std.debug.print("{s}", .{result.stdout});
    if (std.mem.trim(u8, result.stderr, " \r\n").len > 0) std.debug.print("{s}", .{result.stderr});
    if (!ok) {
        std.debug.print("error: makensis could not build the installer from {s}\n", .{script_path});
        return error.MakensisFailed;
    }
    dir.deleteFile(io, manifest_path) catch {};
    dir.deleteFile(io, script_path) catch {};
}

const advapi32 = struct {
    const HKEY_LOCAL_MACHINE: usize = 0x80000002;
    const RRF_RT_REG_SZ: u32 = 0x2;
    extern "advapi32" fn RegGetValueW(hkey: usize, lpSubKey: [*:0]const u16, lpValue: ?[*:0]const u16, dwFlags: u32, pdwType: ?*u32, pvData: ?*anyopaque, pcbData: ?*u32) callconv(.winapi) i32;
};

fn readRegistryDefault(allocator: std.mem.Allocator, subkey: []const u8) ?[]const u8 {
    if (comptime builtin.os.tag != .windows) return null;
    const subkey_w = std.unicode.wtf8ToWtf16LeAllocZ(allocator, subkey) catch return null;
    defer allocator.free(subkey_w);
    var buffer: [1024]u16 = undefined;
    var size: u32 = @sizeOf(@TypeOf(buffer));
    if (advapi32.RegGetValueW(advapi32.HKEY_LOCAL_MACHINE, subkey_w.ptr, null, advapi32.RRF_RT_REG_SZ, null, &buffer, &size) != 0) return null;
    var length: usize = size / 2;
    while (length > 0 and buffer[length - 1] == 0) length -= 1;
    return std.unicode.wtf16LeToWtf8Alloc(allocator, buffer[0..length]) catch null;
}

// ---------------------------------------------------------------------------
// Tests

const test_image = [_]ImageEntry{
    .{ .path = "README.txt", .kind = .file, .size = 100 },
    .{ .path = "app-icon.ico", .kind = .file, .size = 2000 },
    .{ .path = "bin/WebView2Loader.dll", .kind = .file, .size = 150_000 },
    .{ .path = "bin/notes.exe", .kind = .file, .size = 2_000_000 },
    .{ .path = "native-install.json", .kind = .file, .size = 500 },
    .{ .path = "native-launcher.exe", .kind = .file, .size = 120_000 },
    .{ .path = "resources/assets/fonts/mono.ttf", .kind = .file, .size = 40_000 },
    .{ .path = "resources/empty", .kind = .directory },
};

fn testScript(overrides: anytype) Script {
    var script: Script = .{
        .bundle_id = "dev.example.notes",
        .name = "notes",
        .display_name = "Acme Notes",
        .version = "1.2.3",
        .publisher = "Acme",
        .folder_name = "Acme Notes",
        .arch = .x86_64,
        .host = .windows,
        .image_dir = "C:\\build\\zig-out\\package\\notes-1.2.3-windows-ReleaseFast",
        .image = &test_image,
        .icon = "app-icon.ico",
        .registry = &.{
            .{ .key = "Software\\Classes\\.md", .value = "dev.example.notes.Markdown" },
            .{ .key = "Software\\Classes\\dev.example.notes.Markdown\\DefaultIcon", .value = "{install}\\app\\app-icon.ico" },
            .{ .key = "Software\\Classes\\dev.example.notes.Markdown\\shell\\open\\command", .value = "\"{launcher}\" \"%1\"" },
            .{ .key = "Software\\Classes\\acme-notes", .name = "URL Protocol", .value = "" },
        },
        .registry_cleanup = &.{
            .{ .key = "Software\\Classes\\.md", .name = "", .if_value = "dev.example.notes.Markdown" },
            .{ .key = "Software\\Classes\\dev.example.notes.Markdown" },
            .{ .key = "Software\\Classes\\AppUserModelId\\dev.example.notes" },
        },
        .output_path = "C:\\build\\zig-out\\package\\notes-1.2.3-windows-x86_64-setup.exe",
        .languages = &.{ &languages[0], &languages[1] },
    };
    inline for (@typeInfo(@TypeOf(overrides)).@"struct".fields) |field| @field(script, field.name) = @field(overrides, field.name);
    return script;
}

fn render(script: Script) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer output.deinit();
    try write(&output.writer, script);
    return output.toOwnedSlice();
}

fn expectLine(text: []const u8, line: []const u8) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |candidate| {
        if (std.mem.eql(u8, std.mem.trim(u8, candidate, " "), line)) return;
    }
    std.debug.print("missing line: {s}\n", .{line});
    return error.TestExpectedLine;
}

fn expectNoText(text: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, text, needle) != null) {
        std.debug.print("unexpected text: {s}\n", .{needle});
        return error.TestUnexpectedText;
    }
}

const test_key = "\"Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\dev.example.notes\"";

test "a current-user installer installs under LocalAppData without elevating" {
    const text = try render(testScript(.{}));
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "; The Acme Notes 1.2.3 installer"));
    try expectLine(text, "Unicode true");
    try expectLine(text, "SetCompressor /SOLID lzma");
    try expectLine(text, "RequestExecutionLevel user");
    try expectLine(text, "OutFile \"C:\\build\\zig-out\\package\\notes-1.2.3-windows-x86_64-setup.exe\"");
    try expectLine(text, "SetShellVarContext current");
    try expectLine(text, "StrCpy $INSTDIR \"$LOCALAPPDATA\\Programs\\Acme Notes\"");
    try expectLine(text, "Call NativeProbeWritable");
    try expectNoText(text, "MultiUser");
    try expectNoText(text, "PROGRAMFILES64");
    try expectNoText(text, "$(native_admin_required)\" /SD IDOK");
    // The wizard.
    try expectLine(text, "!insertmacro MUI_PAGE_WELCOME");
    try expectNoText(text, "MUI_PAGE_LICENSE");
    try expectLine(text, "!define MUI_PAGE_CUSTOMFUNCTION_LEAVE NativeDirectoryLeave");
    try expectLine(text, "!insertmacro MUI_PAGE_DIRECTORY");
    try expectLine(text, "!define MUI_STARTMENUPAGE_DEFAULTFOLDER \"Acme Notes\"");
    try expectLine(text, "!insertmacro MUI_PAGE_STARTMENU Application $NativeStartMenuFolder");
    try expectLine(text, "!define MUI_FINISHPAGE_RUN_FUNCTION NativeRunApp");
    try expectLine(text, "!define MUI_FINISHPAGE_SHOWREADME_FUNCTION NativeCreateDesktopShortcut");
    try expectNoText(text, "MUI_FINISHPAGE_RUN_NOTCHECKED");
    try expectNoText(text, "MUI_FINISHPAGE_SHOWREADME_NOTCHECKED");
    try expectLine(text, "!define MUI_ICON \"C:\\build\\zig-out\\package\\notes-1.2.3-windows-ReleaseFast\\app-icon.ico\"");
    try expectLine(text, "!define MUI_UNICON \"C:\\build\\zig-out\\package\\notes-1.2.3-windows-ReleaseFast\\app-icon.ico\"");
    // A silent install creates the desktop shortcut the finish page offers.
    try expectLine(text, "Call NativeCreateDesktopShortcut");
    try expectNoText(text, "!finalize");
    try expectNoText(text, "NativeEnsureWebView2");
    try expectNoText(text, "NATIVE_HOOK_");
    try expectLine(text, "VIProductVersion \"1.2.3.0\"");
    try expectLine(text, "${IfNot} ${IsNativeAMD64}");
    try expectLine(text, "${AndIfNot} ${IsNativeARM64}");
}

test "the installed layout and registry entries are the ones the updater reads" {
    const text = try render(testScript(.{}));
    defer std.testing.allocator.free(text);
    // The helper is this image's launcher.
    try expectLine(text, "ReserveFile \"C:\\build\\zig-out\\package\\notes-1.2.3-windows-ReleaseFast\\native-launcher.exe\"");
    try expectLine(text, "File \"/oname=$PLUGINSDIR\\native-setup-helper.exe\" \"C:\\build\\zig-out\\package\\notes-1.2.3-windows-ReleaseFast\\native-launcher.exe\"");
    // A fresh image replaces the installed, staged and previous versions,
    // which move aside first.
    try expectLine(text, "Call NativeSetAside");
    try expectLine(text, "Delete \"$INSTDIR\\.native-switch\"");
    try expectLine(text, "Delete \"$INSTDIR\\notes.exe.old\"");
    // <root>\app\... is the whole image.
    try expectLine(text, "SetOutPath \"$INSTDIR\\app\"");
    try expectLine(text, "File \"C:\\build\\zig-out\\package\\notes-1.2.3-windows-ReleaseFast\\native-install.json\"");
    try expectLine(text, "SetOutPath \"$INSTDIR\\app\\bin\"");
    try expectLine(text, "File \"C:\\build\\zig-out\\package\\notes-1.2.3-windows-ReleaseFast\\bin\\notes.exe\"");
    try expectLine(text, "SetOutPath \"$INSTDIR\\app\\resources\\assets\\fonts\"");
    try expectLine(text, "CreateDirectory \"$INSTDIR\\app\\resources\\empty\"");
    // <root>\<name>.exe and <root>\uninstall.exe.
    try expectLine(text, "File \"/oname=notes.exe\" \"C:\\build\\zig-out\\package\\notes-1.2.3-windows-ReleaseFast\\native-launcher.exe\"");
    try expectLine(text, "WriteUninstaller \"$INSTDIR\\uninstall.exe\"");
    // The uninstall key, in HKCU or HKLM through SHCTX, 64-bit view.
    try expectLine(text, "SetRegView 64");
    try expectLine(text, "WriteRegStr SHCTX " ++ test_key ++ " \"DisplayName\" \"Acme Notes\"");
    try expectLine(text, "WriteRegStr SHCTX " ++ test_key ++ " \"DisplayVersion\" \"1.2.3\"");
    try expectLine(text, "WriteRegStr SHCTX " ++ test_key ++ " \"Publisher\" \"Acme\"");
    try expectLine(text, "WriteRegStr SHCTX " ++ test_key ++ " \"DisplayIcon\" \"$INSTDIR\\app\\app-icon.ico\"");
    try expectLine(text, "WriteRegStr SHCTX " ++ test_key ++ " \"InstallLocation\" \"$INSTDIR\"");
    try expectLine(text, "WriteRegStr SHCTX " ++ test_key ++ " \"UninstallString\" '\"$INSTDIR\\uninstall.exe\"'");
    try expectLine(text, "WriteRegStr SHCTX " ++ test_key ++ " \"QuietUninstallString\" '\"$INSTDIR\\uninstall.exe\" /S'");
    try expectLine(text, "WriteRegDWORD SHCTX " ++ test_key ++ " \"NoModify\" 1");
    try expectLine(text, "WriteRegDWORD SHCTX " ++ test_key ++ " \"NoRepair\" 1");
    // 2,312,600 bytes, rounded up.
    try expectLine(text, "WriteRegDWORD SHCTX " ++ test_key ++ " \"EstimatedSize\" 2259");
    // The app's classes, with the placeholders expanded.
    try expectLine(text, "WriteRegStr SHCTX \"Software\\Classes\\.md\" \"\" \"dev.example.notes.Markdown\"");
    try expectLine(text, "WriteRegStr SHCTX \"Software\\Classes\\dev.example.notes.Markdown\\DefaultIcon\" \"\" \"$INSTDIR\\app\\app-icon.ico\"");
    try expectLine(text, "WriteRegStr SHCTX \"Software\\Classes\\dev.example.notes.Markdown\\shell\\open\\command\" \"\" \"$\\\"$INSTDIR\\notes.exe$\\\" $\\\"%1$\\\"\"");
    try expectLine(text, "WriteRegStr SHCTX \"Software\\Classes\\acme-notes\" \"URL Protocol\" \"\"");
    try expectLine(text, "System::Call 'shell32::SHChangeNotify(i 0x08000000, i 0, p 0, p 0)'");
    // The shortcuts, through the helper.
    try expectLine(text, "StrCpy $R0 \"$SMPROGRAMS\\$NativeStartMenuFolder\\Acme Notes.lnk\"");
    try expectLine(text, "StrCpy $R0 \"$DESKTOP\\Acme Notes.lnk\"");
    try expectLine(text, "ExecWait '\"$PLUGINSDIR\\native-setup-helper.exe\" --installer-helper shortcut \"$INSTDIR\" \"$R0\"' $0");
    try expectLine(text, "ExecWait '\"$PLUGINSDIR\\native-setup-helper.exe\" --installer-helper run-as-user \"$INSTDIR\"'");
    try expectLine(text, "Call NativeWaitUntilClosed");

    // The uninstaller decides its scope as the updater does, and cleans
    // up by the app's rules.
    try expectLine(text, "ReadRegStr $0 HKLM " ++ test_key ++ " \"InstallLocation\"");
    try expectLine(text, "${If} $0 == $INSTDIR");
    try expectLine(text, "CopyFiles /SILENT \"$INSTDIR\\notes.exe\" \"$PLUGINSDIR\\native-setup-helper.exe\"");
    try expectLine(text, "Call un.NativeWaitUntilClosed");
    try expectLine(text, "Call un.NativeSetAside");
    try expectLine(text, "ReadRegStr $0 SHCTX \"Software\\Classes\\.md\" \"\"");
    try expectLine(text, "${If} $0 S== \"dev.example.notes.Markdown\"");
    try expectLine(text, "DeleteRegValue SHCTX \"Software\\Classes\\.md\" \"\"");
    try expectLine(text, "DeleteRegKey /ifempty SHCTX \"Software\\Classes\\.md\"");
    try expectLine(text, "DeleteRegKey SHCTX \"Software\\Classes\\dev.example.notes.Markdown\"");
    try expectLine(text, "DeleteRegKey SHCTX \"Software\\Classes\\AppUserModelId\\dev.example.notes\"");
    try expectLine(text, "DeleteRegKey SHCTX " ++ test_key);
    try expectLine(text, "Delete \"$INSTDIR\\notes.exe\"");
    try expectLine(text, "Delete \"$INSTDIR\\uninstall.exe\"");
    try expectLine(text, "RMDir \"$INSTDIR\"");
}

test "the installer extracts the image manifest alongside the helper before checking the folder" {
    const text = try render(testScript(.{}));
    defer std.testing.allocator.free(text);
    const init = std.mem.indexOf(u8, text, "Function .onInit").?;
    const end = std.mem.indexOfPos(u8, text, init, "FunctionEnd").?;
    try expectLine(text[init..end], "File \"/oname=$PLUGINSDIR\\native-image.files\" \"C:\\build\\zig-out\\package\\notes-1.2.3-windows-x86_64-setup.exe.files\"");
    const check = std.mem.indexOf(u8, text, "Function NativeCheckFolder").?;
    const check_end = std.mem.indexOfPos(u8, text, check, "FunctionEnd").?;
    try expectLine(text[check..check_end], "ExecWait '\"$PLUGINSDIR\\native-setup-helper.exe\" --installer-helper owner \"$INSTDIR\" \"dev.example.notes\" \"$PLUGINSDIR\\native-image.files\"' $0");
}

fn folderCheck(text: []const u8) []const u8 {
    const start = std.mem.indexOf(u8, text, "Function NativeCheckFolder\n").?;
    return text[start..std.mem.indexOfPos(u8, text, start, "FunctionEnd").?];
}

test "only file and path not found skip ownership on a failed attribute query" {
    const text = try render(testScript(.{}));
    defer std.testing.allocator.free(text);
    const check = folderCheck(text);
    try expectNoText(check, "${FileExists}");
    try std.testing.expect(std.mem.indexOf(u8, check,
        \\  StrCpy $0 $INSTDIR
        \\  System::Call 'kernel32::GetFileAttributesW(w r0) i.r0 ?e'
        \\  Pop $1
        \\  ${If} $0 == ${INVALID_FILE_ATTRIBUTES}
        \\    StrCmp $1 ${ERROR_FILE_NOT_FOUND} folder_ready
        \\    StrCmp $1 ${ERROR_PATH_NOT_FOUND} folder_ready
        \\    Push "$(native_folder_query_failed)"
        \\    Return
        \\  ${EndIf}
    ) != null);
}

test "a search with no matches skips ownership but a failed first lookup stops installation" {
    const text = try render(testScript(.{}));
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, folderCheck(text),
        \\  StrCpy $0 "$INSTDIR\*"
        \\  System::Call 'kernel32::FindFirstFileW(w r0, p r2) p.r3 ?e'
        \\  Pop $1
        \\  ${If} $3 == ${INVALID_HANDLE_VALUE}
        \\    System::Free $2
        \\    StrCmp $1 ${ERROR_FILE_NOT_FOUND} folder_ready
        \\    Push "$(native_folder_unreadable)"
        \\    Return
        \\  ${EndIf}
    ) != null);
}

test "the first entry other than dot and dot-dot requires the owner helper" {
    const text = try render(testScript(.{}));
    defer std.testing.allocator.free(text);
    const check = folderCheck(text);
    const before = check[0..std.mem.indexOf(u8, check, "--installer-helper owner").?];
    try expectNoText(before, "${DirState}");
    try std.testing.expect(std.mem.indexOf(u8, before,
        \\    ${If} $4 != "."
        \\    ${AndIf} $4 != ".."
        \\      StrCpy $0 1
        \\      ${ExitDo}
        \\    ${EndIf}
        \\    System::Call 'kernel32::FindNextFileW(p r3, p r2) i.r0 ?e'
    ) != null);
    try expectLine(before, "${If} $0 != 0");
    try std.testing.expectEqual(1, std.mem.count(u8, text, "--installer-helper owner"));
}

test "only normal end of enumeration after dot entries skips the owner helper" {
    const text = try render(testScript(.{}));
    defer std.testing.allocator.free(text);
    const check = folderCheck(text);
    try std.testing.expect(std.mem.indexOf(u8, check,
        \\    System::Call 'kernel32::FindNextFileW(p r3, p r2) i.r0 ?e'
        \\    Pop $1
        \\  ${LoopWhile} $0 != 0
        \\  System::Call 'kernel32::FindClose(p r3)'
        \\  System::Free $2
        \\  ${If} $0 != 0
        \\    ClearErrors
        \\    ExecWait
    ) != null);
    const after = check[std.mem.indexOf(u8, check, "--installer-helper owner").?..];
    try std.testing.expect(std.mem.indexOf(u8, after,
        \\  ${ElseIf} $1 != ${ERROR_NO_MORE_FILES}
        \\    Push "$(native_folder_unreadable)"
        \\    Return
        \\  ${EndIf}
        \\folder_ready:
    ) != null);
}

test "both installer entry points abort on a folder query error before removing files" {
    for (std.enums.values(InstallMode)) |mode| {
        const text = try render(testScript(.{ .install_mode = mode }));
        defer std.testing.allocator.free(text);
        const check = folderCheck(text);
        try expectLine(check, "Push \"$(native_folder_query_failed)\"");
        try expectLine(check, "Push \"$(native_folder_unreadable)\"");
        try expectLine(text, "!define MUI_PAGE_CUSTOMFUNCTION_LEAVE NativeDirectoryLeave");
        try std.testing.expect(std.mem.indexOf(u8, text,
            \\Function NativeDirectoryLeave
            \\  Call NativeCheckFolder
            \\  Pop $0
            \\  ${If} $0 != ""
            \\    MessageBox MB_OK|MB_ICONEXCLAMATION $0
            \\    Abort
            \\  ${EndIf}
        ) != null);
        const install = text[std.mem.indexOf(u8, text, "Section \"-Install\"").?..];
        const before_delete = install[0..std.mem.indexOf(u8, install, "Call NativeSetAside").?];
        try expectNoText(before_delete, "  Delete ");
        try std.testing.expect(std.mem.indexOf(u8, before_delete,
            \\  Call NativeCheckFolder
            \\  Pop $0
            \\  ${If} $0 != ""
            \\    MessageBox MB_OK|MB_ICONSTOP $0 /SD IDOK
            \\    SetErrorLevel 1
            \\    Abort
            \\  ${EndIf}
        ) != null);
    }
}

test "folder query and enumeration failures report the Windows error in both languages" {
    const text = try render(testScript(.{}));
    defer std.testing.allocator.free(text);
    try expectLine(text, "LangString native_folder_query_failed ${LANG_ENGLISH} \"The installer could not read the attributes of $INSTDIR (Windows error $1). Check your permissions or choose another folder.\"");
    try expectLine(text, "LangString native_folder_query_failed ${LANG_SIMPCHINESE} \"安装程序无法读取 $INSTDIR 的属性（Windows 错误代码 $1）。请检查访问权限或选择其他文件夹。\"");
    try expectLine(text, "LangString native_folder_unreadable ${LANG_ENGLISH} \"The installer could not list the contents of $INSTDIR (Windows error $1). Check your permissions or choose another folder.\"");
    try expectLine(text, "LangString native_folder_unreadable ${LANG_SIMPCHINESE} \"安装程序无法列出 $INSTDIR 的内容（Windows 错误代码 $1）。请检查访问权限或选择其他文件夹。\"");
}

test "a blocked owner helper reports a launch failure in both languages" {
    const text = try render(testScript(.{}));
    defer std.testing.allocator.free(text);
    const check = folderCheck(text);
    const result = check[std.mem.indexOf(u8, check, "--installer-helper owner").?..];
    try std.testing.expect(std.mem.indexOf(u8, result, "${If} ${Errors}\n      Push \"$(native_folder_check_start_failed)\"\n      Return") != null);
    try expectLine(text, "LangString native_folder_check_start_failed ${LANG_ENGLISH} \"The installer could not check $INSTDIR because the setup helper could not start. Check whether security software blocked it.\"");
    try expectLine(text, "LangString native_folder_check_start_failed ${LANG_SIMPCHINESE} \"安装程序无法检查 $INSTDIR，因为辅助程序未能启动。请检查安全软件是否拦截了它。\"");
}

test "only owner exit code one reports another app and other failures include the exit code" {
    const text = try render(testScript(.{}));
    defer std.testing.allocator.free(text);
    const check = folderCheck(text);
    const result = check[std.mem.indexOf(u8, check, "--installer-helper owner").?..];
    try std.testing.expect(std.mem.indexOf(u8, result,
        \\    ${ElseIf} $0 == 1
        \\      Push "$(native_folder_holds_other)"
        \\      Return
        \\    ${ElseIf} $0 != 0
        \\      Push "$(native_folder_check_failed)"
        \\      Return
    ) != null);
    try expectLine(text, "LangString native_folder_check_failed ${LANG_ENGLISH} \"The installer could not check $INSTDIR because the setup helper exited with code $0.\"");
    try expectLine(text, "LangString native_folder_check_failed ${LANG_SIMPCHINESE} \"安装程序无法检查 $INSTDIR，辅助程序异常退出，退出码为 $0。\"");
}

test "an install that stops partway leaves a folder the next install takes" {
    const text = try render(testScript(.{}));
    defer std.testing.allocator.free(text);
    // The configuration that marks the folder as this app's is the first
    // file of the image, ahead of every file that sorts before it.
    const image_dir = "C:\\build\\zig-out\\package\\notes-1.2.3-windows-ReleaseFast\\";
    const install = std.mem.indexOf(u8, text, "Section \"-Install\"").?;
    const config = std.mem.indexOfPos(u8, text, install, "  File \"" ++ image_dir ++ "native-install.json\"").?;
    for ([_][]const u8{ "README.txt", "app-icon.ico", "bin\\WebView2Loader.dll", "bin\\notes.exe", "native-launcher.exe", "resources\\assets\\fonts\\mono.ttf" }) |file| {
        const line = try std.mem.concat(std.testing.allocator, u8, &.{ "  File \"", image_dir, file, "\"" });
        defer std.testing.allocator.free(line);
        try std.testing.expect(config < std.mem.indexOfPos(u8, text, install, line).?);
    }
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "  File \"" ++ image_dir ++ "native-install.json\""));
    // Even a recorded location must pass the checks for links and foreign images.
    try expectNoText(folderCheck(text), "InstallLocation");
    // The installed folder is offered again while any image is left in it.
    try expectLine(text, "${AndIf} ${FileExists} \"$0\\app\\*.*\"");
}

fn functionBody(text: []const u8, comptime name: []const u8) []const u8 {
    const start = std.mem.indexOf(u8, text, "Function " ++ name ++ "\n").?;
    return text[start..std.mem.indexOfPos(u8, text, start, "FunctionEnd").?];
}

fn sectionBody(text: []const u8, comptime header: []const u8) []const u8 {
    const start = std.mem.indexOf(u8, text, header).?;
    return text[start..std.mem.indexOfPos(u8, text, start, "SectionEnd").?];
}

test "the app is closed only with the user's consent, and never when silent" {
    const text = try render(testScript(.{}));
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text,
        \\!macro NATIVE_WAIT_UNTIL_CLOSED
        \\  StrCpy $R2 0
        \\  ${Do}
        \\    ClearErrors
        \\    ExecWait '"$PLUGINSDIR\native-setup-helper.exe" --installer-helper running "$INSTDIR"' $0
        \\    ${If} ${Errors}
        \\    ${OrIf} $0 != 1
        \\      Return
        \\    ${EndIf}
        \\    ${If} ${Silent}
        \\      SetErrorLevel 2
        \\      Quit
        \\    ${EndIf}
        \\    ${If} $R2 == 0
        \\      MessageBox MB_OKCANCEL|MB_ICONEXCLAMATION "$(native_running)" IDOK native_running_close
        \\    ${Else}
        \\      MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "$(native_running_close_failed)" IDRETRY native_running_close
        \\    ${EndIf}
        \\    SetErrorLevel 3
        \\    Abort
        \\    native_running_close:
        \\    StrCpy $R2 1
        \\    ExecWait '"$PLUGINSDIR\native-setup-helper.exe" --installer-helper close "$INSTDIR"'
        \\  ${Loop}
        \\!macroend
    ) != null);
    // The installer and the uninstaller ask the same helper copy.
    try expectLine(functionBody(text, "NativeWaitUntilClosed"), "!insertmacro NATIVE_WAIT_UNTIL_CLOSED");
    try expectLine(functionBody(text, "un.NativeWaitUntilClosed"), "!insertmacro NATIVE_WAIT_UNTIL_CLOSED");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "--installer-helper close"));
    try expectLine(text, "LangString native_running ${LANG_ENGLISH} \"$(^Name) is running. Choose OK to close it and continue.\"");
    try expectLine(text, "LangString native_running ${LANG_SIMPCHINESE} \"$(^Name) 正在运行。点击“确定”将其关闭并继续。\"");
}

test "setup and uninstall clean up the parked backup even with an older launcher" {
    const text = try render(testScript(.{}));
    defer std.testing.allocator.free(text);
    const remove = "RMDir /r \"$INSTDIR\\.native-switch-prev\"";
    inline for (.{ "NativeSetAside", "un.NativeSetAside" }) |name| {
        try expectLine(functionBody(text, name), remove);
    }
    try expectLine(functionBody(text, "NativeSetAside"), "${OrIf} ${FileExists} \"$INSTDIR\\.native-switch-prev\\*.*\"");
    const uninstall = sectionBody(text, "Section \"Uninstall\"");
    try expectLine(uninstall, remove);
    try std.testing.expect(std.mem.indexOf(u8, uninstall, "Call un.NativeSetAside").? < std.mem.indexOf(u8, uninstall, remove).?);
}

test "a downgraded helper cannot hide a failed parked backup deletion" {
    inline for (.{ InstallMode.current_user, InstallMode.per_machine }) |mode| {
        const text = try render(testScript(.{ .install_mode = mode }));
        defer std.testing.allocator.free(text);
        const uninstall = sectionBody(text, "Section \"Uninstall\"");
        const after_move = uninstall[std.mem.indexOf(u8, uninstall, "Call un.NativeSetAside").?..];
        const cleanup = std.mem.indexOf(u8, after_move, "--installer-helper clean-up").?;
        const before = after_move[0..cleanup];
        const after = after_move[cleanup..];
        try std.testing.expect(std.mem.indexOf(u8, before,
            \\  StrCpy $R2 8
            \\  ${DoWhile} ${FileExists} "$INSTDIR\.native-switch-prev\*.*"
            \\    ClearErrors
            \\    RMDir /r "$INSTDIR\.native-switch-prev"
            \\    ${IfNot} ${Errors}
            \\      ${ExitDo}
            \\    ${EndIf}
            \\    ${If} $R2 == 0
            \\      Rename "$INSTDIR\.native-switch-prev" "$INSTDIR\.native-old"
            \\      ${ExitDo}
            \\    ${EndIf}
            \\    Sleep 250
            \\    IntOp $R2 $R2 - 1
            \\  ${Loop}
        ) != null);
        // A helper may be missing, or may return success without ever
        // looking at the parked folder. Only exit 1 confirms scheduling.
        try std.testing.expect(std.mem.indexOf(u8, after,
            \\  ${If} ${Errors}
            \\    StrCpy $0 0
            \\  ${EndIf}
            \\  ${If} ${FileExists} "$INSTDIR\.native-switch-prev\*.*"
            \\    StrCpy $0 2
            \\  ${ElseIf} $0 != 1
            \\  ${AndIf} ${FileExists} "$INSTDIR\.native-old\*.*"
            \\    StrCpy $0 2
            \\  ${EndIf}
        ) != null);
        try std.testing.expect(std.mem.indexOf(u8, after,
            \\  ${ElseIf} $0 == 2
            \\    MessageBox MB_OK|MB_ICONINFORMATION "$(native_uninstall_left_manual)" /SD IDOK
            \\    SetErrorLevel 3010
        ) != null);
    }
}

test "the installed version moves aside, and a held file lists its programs with Retry and Cancel" {
    const text = try render(testScript(.{}));
    defer std.testing.allocator.free(text);
    inline for (.{ "NativeSetAside", "un.NativeSetAside" }) |name| {
        const body = functionBody(text, name);
        try expectLine(body, "ExecWait '\"$PLUGINSDIR\\native-setup-helper.exe\" --installer-helper set-aside \"$INSTDIR\" \"notes.exe\" \"$PLUGINSDIR\\native-in-use.txt\"' $0");
        // Done, or anything but "held" stops with the old message.
        try std.testing.expect(std.mem.indexOf(u8, body,
            \\    ${If} $0 == 0
            \\      Return
            \\    ${EndIf}
            \\    ${If} $0 != 1
            \\      MessageBox MB_OK|MB_ICONSTOP "$(native_remove_failed)" /SD IDOK
            \\      SetErrorLevel 1
            \\      Abort
            \\    ${EndIf}
            \\    ${If} ${Silent}
            \\      SetErrorLevel 4
            \\      Quit
            \\    ${EndIf}
        ) != null);
        try expectLine(body, "FileReadUTF16LE $1 $2");
        try expectLine(body, "MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION \"$(native_files_in_use)\" IDRETRY native_in_use_retry");
        try expectLine(body, "MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION \"$(native_files_in_use_unknown)\" IDRETRY native_in_use_retry");
        try std.testing.expect(std.mem.indexOf(u8, body, "SetErrorLevel 3\n    Abort\n    native_in_use_retry:\n  ${Loop}") != null);
        // Removing in place is only the fallback for a helper that cannot
        // start or does not know the verb.
        const fallback = body[std.mem.indexOf(u8, body, "${If} ${Errors}\n    ${OrIf} $0 == 3\n").?..std.mem.indexOf(u8, body, "${If} $0 == 0").?];
        try expectLine(fallback, "RMDir /r \"$INSTDIR\\app\"");
        try std.testing.expectEqual(image_folders.len, std.mem.count(u8, body, "RMDir /r"));
    }
    // Only the installer checks the fallback's result: a version left in
    // place would be overwritten in part.
    try expectLine(functionBody(text, "NativeSetAside"), "MessageBox MB_OK|MB_ICONSTOP \"$(native_remove_failed)\" /SD IDOK");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, functionBody(text, "un.NativeSetAside"), "remove_failed"));
    // The uninstaller also covers an older helper that skipped the backup.
    try std.testing.expectEqual(2 * image_folders.len + 1, std.mem.count(u8, text, "RMDir /r"));
    const install = sectionBody(text, "Section \"-Install\"");
    try expectNoText(install, "RMDir /r");
    try std.testing.expect(std.mem.indexOf(u8, install, "Call NativeWaitUntilClosed").? < std.mem.indexOf(u8, install, "Call NativeSetAside").?);
    try std.testing.expect(std.mem.indexOf(u8, install, "Call NativeSetAside").? < std.mem.indexOf(u8, install, "File \"C:\\build").?);
    try expectLine(text, "LangString native_files_in_use ${LANG_ENGLISH} \"These programs are using files of $(^Name) in $INSTDIR:$\\r$\\n$\\r$\\n$R1$\\r$\\nClose them, then choose Retry. Nothing has been changed yet.\"");
    try expectLine(text, "LangString native_files_in_use ${LANG_SIMPCHINESE} \"以下程序正在使用 $INSTDIR 中 $(^Name) 的文件：$\\r$\\n$\\r$\\n$R1$\\r$\\n请关闭这些程序，然后点击“重试”。目前尚未做任何更改。\"");
}

test "the uninstaller removes nothing before the app has moved aside and reports what is left" {
    const text = try render(testScript(.{}));
    defer std.testing.allocator.free(text);
    const uninstall = sectionBody(text, "Section \"Uninstall\"");
    const copy = std.mem.indexOf(u8, uninstall, "CopyFiles /SILENT").?;
    const wait = std.mem.indexOf(u8, uninstall, "Call un.NativeWaitUntilClosed").?;
    const set_aside_call = std.mem.indexOf(u8, uninstall, "Call un.NativeSetAside").?;
    try std.testing.expect(std.mem.indexOf(u8, uninstall, "InitPluginsDir").? < copy);
    try std.testing.expect(copy < wait and wait < set_aside_call);
    // Shortcuts, registry values and the uninstall entry go only after.
    for ([_][]const u8{ "ReadRegStr $0 SHCTX " ++ test_key ++ " \"NativeSdkShortcut\"", "DeleteRegKey SHCTX \"Software\\Classes\\dev.example.notes.Markdown\"", "DeleteRegKey SHCTX " ++ test_key ++ "\n", "Delete \"$INSTDIR\\uninstall.exe\"" }) |step| {
        try std.testing.expect(set_aside_call < std.mem.indexOf(u8, uninstall, step).?);
    }
    try std.testing.expect(std.mem.indexOf(u8, uninstall,
        \\  Delete "$INSTDIR\uninstall.exe"
        \\  SetOutPath "$TEMP"
        \\  ClearErrors
        \\  ExecWait '"$PLUGINSDIR\native-setup-helper.exe" --installer-helper clean-up "$INSTDIR" "dev.example.notes" "$NativeScope"' $0
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, uninstall,
        \\  ${If} $0 == 1
        \\    ${If} $NativeScope == machine
        \\      MessageBox MB_OK|MB_ICONINFORMATION "$(native_uninstall_left_restart)" /SD IDOK
        \\    ${Else}
        \\      MessageBox MB_OK|MB_ICONINFORMATION "$(native_uninstall_left_sign_in)" /SD IDOK
        \\    ${EndIf}
        \\    SetErrorLevel 3010
        \\  ${ElseIf} $0 == 2
        \\    MessageBox MB_OK|MB_ICONINFORMATION "$(native_uninstall_left_manual)" /SD IDOK
        \\    SetErrorLevel 3010
        \\  ${EndIf}
        \\  RMDir "$INSTDIR"
    ) != null);
    // NSIS's /REBOOTOK schedules nothing for an unelevated uninstaller.
    try expectNoText(text, "REBOOTOK");
    try expectLine(text, "LangString native_uninstall_left_sign_in ${LANG_ENGLISH} \"Some files in $INSTDIR are in use and could not be removed yet. Windows removes them the next time you sign in.\"");
    try expectLine(text, "LangString native_uninstall_left_sign_in ${LANG_SIMPCHINESE} \"$INSTDIR 中有些文件正在使用，暂时无法删除。Windows 会在你下次登录时删除它们。\"");
}

test "a per-machine installer elevates, installs under Program Files and refuses a per-user copy" {
    const text = try render(testScript(.{ .install_mode = InstallMode.per_machine, .arch = Arch.aarch64 }));
    defer std.testing.allocator.free(text);
    try expectLine(text, "RequestExecutionLevel admin");
    try expectLine(text, "UserInfo::GetAccountType");
    try expectLine(text, "MessageBox MB_OK|MB_ICONSTOP \"$(native_admin_required)\" /SD IDOK");
    try expectLine(text, "SetShellVarContext all");
    try expectLine(text, "StrCpy $INSTDIR \"$PROGRAMFILES64\\Acme Notes\"");
    try expectLine(text, "ReadRegStr $0 HKCU " ++ test_key ++ " \"DisplayName\"");
    try expectLine(text, "MessageBox MB_OK|MB_ICONSTOP \"$(native_user_install_exists)\" /SD IDOK");
    try expectNoText(text, "NativeProbeWritable");
    try expectNoText(text, "LOCALAPPDATA");
    try expectNoText(text, "MultiUser");
    try expectLine(text, "${IfNot} ${IsNativeARM64}");
    try expectNoText(text, "IsNativeAMD64");
}

test "an installer for both scopes lets MultiUser ask" {
    const text = try render(testScript(.{ .install_mode = InstallMode.both }));
    defer std.testing.allocator.free(text);
    try expectNoText(text, "RequestExecutionLevel");
    try expectLine(text, "!define MULTIUSER_EXECUTIONLEVEL Highest");
    try expectLine(text, "!define MULTIUSER_MUI");
    try expectLine(text, "!define MULTIUSER_INSTALLMODE_COMMANDLINE");
    try expectLine(text, "!define MULTIUSER_INSTALLMODE_DEFAULT_REGISTRY_KEY " ++ test_key);
    try expectLine(text, "!define MULTIUSER_INSTALLMODE_FUNCTION NativeInstallModeChanged");
    try expectLine(text, "!include MultiUser.nsh");
    try expectLine(text, "!insertmacro MULTIUSER_PAGE_INSTALLMODE");
    try expectLine(text, "!insertmacro MULTIUSER_INIT");
    try expectLine(text, "${If} $MultiUser.InstallMode == \"AllUsers\"");
    try expectLine(text, "StrCpy $INSTDIR \"$PROGRAMFILES64\\Acme Notes\"");
    try expectLine(text, "StrCpy $INSTDIR \"$LOCALAPPDATA\\Programs\\Acme Notes\"");
    try expectLine(text, "Call NativeProbeWritable");
    try expectLine(text, "ReadRegStr $0 HKCU " ++ test_key ++ " \"DisplayName\"");
    // The mode page comes before the directory page.
    try std.testing.expect(std.mem.indexOf(u8, text, "MULTIUSER_PAGE_INSTALLMODE").? < std.mem.indexOf(u8, text, "MUI_PAGE_DIRECTORY").?);
}

test "the license, directory page, finish defaults and languages follow the manifest" {
    const zh = [_]*const Language{&languages[1]};
    const text = try render(testScript(.{
        .license = "C:\\project\\LICENSE.rtf",
        .allow_change_directory = false,
        .desktop_shortcut = false,
        .run_after_finish = false,
        .languages = @as([]const *const Language, &zh),
    }));
    defer std.testing.allocator.free(text);
    try expectLine(text, "!insertmacro MUI_PAGE_LICENSE \"C:\\project\\LICENSE.rtf\"");
    try expectNoText(text, "MUI_PAGE_DIRECTORY");
    try expectNoText(text, "NativeDirectoryLeave");
    try expectLine(text, "!define MUI_FINISHPAGE_RUN_NOTCHECKED");
    try expectLine(text, "!define MUI_FINISHPAGE_SHOWREADME_NOTCHECKED");
    try expectLine(text, "!insertmacro MUI_LANGUAGE \"SimpChinese\"");
    try expectNoText(text, "MUI_LANGUAGE \"English\"");
    try expectLine(text, "LangString native_desktop_shortcut ${LANG_SIMPCHINESE} \"创建桌面快捷方式\"");
    try expectNoText(text, "LANG_ENGLISH");
    // Silent installs follow the default: no desktop shortcut.
    try expectNoText(text, "${If} ${Silent}\n    Call NativeCreateDesktopShortcut");

    const both = try render(testScript(.{}));
    defer std.testing.allocator.free(both);
    // The first language is the fallback.
    try std.testing.expect(std.mem.indexOf(u8, both, "MUI_LANGUAGE \"English\"").? < std.mem.indexOf(u8, both, "MUI_LANGUAGE \"SimpChinese\"").?);
    inline for (@typeInfo(Strings).@"struct".fields) |field| {
        try std.testing.expect(std.mem.indexOf(u8, both, "LangString native_" ++ field.name ++ " ${LANG_ENGLISH} ") != null);
        try std.testing.expect(std.mem.indexOf(u8, both, "LangString native_" ++ field.name ++ " ${LANG_SIMPCHINESE} ") != null);
    }
}

test "hooks are included and each runs only when the file defines it" {
    const text = try render(testScript(.{ .hooks = "C:\\project\\installer\\hooks.nsh" }));
    defer std.testing.allocator.free(text);
    try expectLine(text, "!include \"C:\\project\\installer\\hooks.nsh\"");
    inline for (.{ "PREINSTALL", "POSTINSTALL", "PREUNINSTALL", "POSTUNINSTALL" }) |name| {
        try expectLine(text, "!ifmacrodef NATIVE_HOOK_" ++ name);
        try expectLine(text, "!insertmacro NATIVE_HOOK_" ++ name);
    }
    // Pre-install runs after the checks and before anything is replaced.
    const pre = std.mem.indexOf(u8, text, "!insertmacro NATIVE_HOOK_PREINSTALL").?;
    try std.testing.expect(std.mem.indexOf(u8, text, "Call NativeWaitUntilClosed").? < pre);
    try std.testing.expect(pre < std.mem.indexOf(u8, text, "Call NativeSetAside").?);
    // Pre-uninstall runs before anything is removed or moved aside.
    const pre_uninstall = std.mem.indexOf(u8, text, "!insertmacro NATIVE_HOOK_PREUNINSTALL").?;
    try std.testing.expect(std.mem.indexOf(u8, text, "Call un.NativeWaitUntilClosed").? < pre_uninstall);
    try std.testing.expect(pre_uninstall < std.mem.indexOf(u8, text, "Call un.NativeSetAside").?);
}

test "WebView2 is checked as Tauri does and fetched through the helper" {
    const text = try render(testScript(.{ .webview2 = Script.WebView2{} }));
    defer std.testing.allocator.free(text);
    try expectLine(text, "Call NativeEnsureWebView2");
    try expectLine(text, "ReadRegStr $0 HKLM32 \"" ++ webview2_client_key ++ "\" \"pv\"");
    try expectLine(text, "ReadRegStr $0 HKCU \"" ++ webview2_client_key ++ "\" \"pv\"");
    try expectLine(text, "${OrIf} $0 == \"0.0.0.0\"");
    try expectLine(text, "ExecWait '\"$PLUGINSDIR\\native-setup-helper.exe\" --installer-helper webview2-bootstrapper \"$PLUGINSDIR\\MicrosoftEdgeWebview2Setup.exe\"' $0");
    try expectLine(text, "ExecWait '\"$PLUGINSDIR\\MicrosoftEdgeWebview2Setup.exe\" /silent /install' $0");
    try expectNoText(text, "VersionCompare");
    try expectNoText(text, "WordFunc.nsh");
    try expectNoText(text, "NSISdl");

    const minimum = try render(testScript(.{ .webview2 = Script.WebView2{ .min_version = "110.0.1587.40" } }));
    defer std.testing.allocator.free(minimum);
    try expectLine(minimum, "!include WordFunc.nsh");
    try expectLine(minimum, "${VersionCompare} \"110.0.1587.40\" $0 $1");
    try expectLine(minimum, "Call NativeUpdateWebView2");
    try expectLine(minimum, "ExecWait '\"$1\" /install appguid=" ++ webview2_app_guid ++ "&needsadmin=$2' $0");
}

test "sign_command signs the installer and the uninstaller through makensis" {
    const allocator = std.testing.allocator;
    const words = try parseSignCommand(allocator, "signtool sign /fd sha256 /f \"C:\\Keys\\code signing.pfx\" %1");
    defer {
        for (words) |word| allocator.free(word);
        allocator.free(words);
    }
    try std.testing.expectEqual(@as(usize, 7), words.len);
    try std.testing.expectEqualStrings("C:\\Keys\\code signing.pfx", words[5]);

    const windows = try render(testScript(.{ .sign_command = words }));
    defer allocator.free(windows);
    try expectLine(windows, "!finalize '\"signtool\" \"sign\" \"/fd\" \"sha256\" \"/f\" \"C:\\Keys\\code signing.pfx\" \"%1\"' = 0");
    try expectLine(windows, "!uninstfinalize '\"signtool\" \"sign\" \"/fd\" \"sha256\" \"/f\" \"C:\\Keys\\code signing.pfx\" \"%1\"' = 0");

    const posix = try render(testScript(.{ .sign_command = words, .host = Host.posix, .image_dir = "/build/zig-out/package/notes", .output_path = "/build/zig-out/package/notes-setup.exe" }));
    defer allocator.free(posix);
    try expectLine(posix, "!finalize \"'signtool' 'sign' '/fd' 'sha256' '/f' 'C:\\Keys\\code signing.pfx' '%1'\" = 0");
    try expectLine(posix, "File \"/build/zig-out/package/notes/bin/notes.exe\"");

    const argv = try signArgv(allocator, words, "C:\\out\\bin\\notes.exe");
    defer {
        for (argv) |arg| allocator.free(arg);
        allocator.free(argv);
    }
    try std.testing.expectEqualStrings("C:\\out\\bin\\notes.exe", argv[6]);
    try std.testing.expectEqualStrings("signtool", argv[0]);

    for ([_][]const u8{ "", "signtool sign", "sign \"%1", "sign %SECRET% %1", "sign $KEY %1", "sign '%1'", "sign `x` %1", "sign %2", "sign\n%1", "\"\" %1" }) |bad| {
        try std.testing.expectError(error.InvalidSignCommand, parseSignCommand(allocator, bad));
    }
}

test "text from the manifest is escaped and paths the compiler reads are checked" {
    const text = try render(testScript(.{ .display_name = "Acme \"Pro\" & $HOME", .publisher = "A'cme", .folder_name = "Acme Pro" }));
    defer std.testing.allocator.free(text);
    try expectLine(text, "Name \"Acme $\\\"Pro$\\\" & $$HOME\" \"Acme $\\\"Pro$\\\" && $$HOME\"");
    try expectLine(text, "WriteRegStr SHCTX " ++ test_key ++ " \"Publisher\" \"A$\\'cme\"");

    try std.testing.expectError(error.InvalidInstallerPath, render(testScript(.{ .image_dir = "C:\\build\\${NSISDIR}" })));
    try std.testing.expectError(error.InvalidInstallerPath, render(testScript(.{ .output_path = "C:\\$%TEMP%\\setup.exe" })));
    try std.testing.expectError(error.InvalidInstallerPath, render(testScript(.{ .license = "C:\\a\"b.txt" })));
    const bad_image = [_]ImageEntry{.{ .path = "bin/$x.dll", .kind = .file }};
    try std.testing.expectError(error.InvalidInstallerPath, render(testScript(.{ .image = @as([]const ImageEntry, &bad_image) })));
}

test "the publisher is the uninstall entry's Publisher and the setup program's CompanyName" {
    const text = try render(testScript(.{ .publisher = "示例软件 \"Beta\"" }));
    defer std.testing.allocator.free(text);
    try expectLine(text, "WriteRegStr SHCTX " ++ test_key ++ " \"Publisher\" \"示例软件 $\\\"Beta$\\\"\"");
    try expectLine(text, "VIAddVersionKey /LANG=${LANG_ENGLISH} \"CompanyName\" \"示例软件 $\\\"Beta$\\\"\"");

    // Without one, the entry has no Publisher value (an earlier version's
    // goes) and the company name stays empty.
    const without = try render(testScript(.{ .publisher = "" }));
    defer std.testing.allocator.free(without);
    try expectNoText(without, "WriteRegStr SHCTX " ++ test_key ++ " \"Publisher\"");
    try expectLine(without, "DeleteRegValue SHCTX " ++ test_key ++ " \"Publisher\"");
    try expectLine(without, "VIAddVersionKey /LANG=${LANG_ENGLISH} \"CompanyName\" \"\"");
}

test "the image omits the portable registration script and keeps empty folders" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-windows-nsis-image";
    try cwd.deleteTree(io, root);
    defer cwd.deleteTree(io, root) catch {};
    try cwd.createDirPath(io, root ++ "/bin");
    try cwd.createDirPath(io, root ++ "/install");
    try cwd.createDirPath(io, root ++ "/resources/empty");
    try cwd.writeFile(io, .{ .sub_path = root ++ "/bin/notes.exe", .data = "app" });
    try cwd.writeFile(io, .{ .sub_path = root ++ "/install/register-file-types.ps1", .data = "script" });
    try cwd.writeFile(io, .{ .sub_path = root ++ "/native-install.json", .data = "{}" });

    const image = try collectImage(arena_state.allocator(), io, root);
    try std.testing.expectEqual(@as(usize, 3), image.len);
    try std.testing.expectEqualStrings("bin/notes.exe", image[0].path);
    try std.testing.expectEqual(@as(u64, 3), image[0].size);
    try std.testing.expectEqualStrings("native-install.json", image[1].path);
    try std.testing.expectEqualStrings("resources/empty", image[2].path);
    try std.testing.expect(image[2].kind == .directory);

    var manifest: std.Io.Writer.Allocating = .init(arena_state.allocator());
    try writeImageManifest(&manifest.writer, image);
    try std.testing.expectEqualStrings("bin/notes.exe\x00native-install.json\x00", manifest.written());
}

fn fakeRegistry(allocator: std.mem.Allocator, subkey: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, subkey, "Software\\WOW6432Node\\NSIS")) return allocator.dupe(u8, "D:\\NSIS") catch null;
    if (std.mem.eql(u8, subkey, "Software\\NSIS")) return allocator.dupe(u8, "E:\\Tools\\NSIS\\") catch null;
    return null;
}

fn noRegistry(_: std.mem.Allocator, _: []const u8) ?[]const u8 {
    return null;
}

test "makensis is looked for on PATH, then where NSIS recorded its folder, then under Program Files" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = std.process.Environ.Map.init(arena);
    try env.put("PATH", "C:\\Windows\\system32;\"C:\\Program Files\\Git\\cmd\";;C:\\bin\\");
    try env.put("ProgramFiles(x86)", "C:\\Program Files (x86)");
    try env.put("ProgramFiles", "C:\\Program Files");

    const windows = try candidates(arena, .{ .env_map = &env, .host = .windows, .readRegistry = fakeRegistry });
    const expected = [_][]const u8{
        "C:\\Windows\\system32\\makensis.exe",
        "C:\\Program Files\\Git\\cmd\\makensis.exe",
        "C:\\bin\\makensis.exe",
        "D:\\NSIS\\makensis.exe",
        "E:\\Tools\\NSIS\\makensis.exe",
        "C:\\Program Files (x86)\\NSIS\\makensis.exe",
        "C:\\Program Files\\NSIS\\makensis.exe",
    };
    try std.testing.expectEqual(expected.len, windows.len);
    for (expected, windows) |want, got| try std.testing.expectEqualStrings(want, got);

    // --makensis is the only place looked.
    const explicit = try candidates(arena, .{ .explicit = "D:\\nsis-3.10\\makensis.exe", .env_map = &env, .host = .windows, .readRegistry = fakeRegistry });
    try std.testing.expectEqual(@as(usize, 1), explicit.len);
    try std.testing.expectEqualStrings("D:\\nsis-3.10\\makensis.exe", explicit[0]);

    // Other hosts: PATH only, no registry.
    var posix_env = std.process.Environ.Map.init(arena);
    try posix_env.put("PATH", "/usr/local/bin:/usr/bin");
    const posix = try candidates(arena, .{ .env_map = &posix_env, .host = .posix, .readRegistry = fakeRegistry });
    try std.testing.expectEqual(@as(usize, 2), posix.len);
    try std.testing.expectEqualStrings("/usr/local/bin/makensis", posix[0]);
    try std.testing.expectEqualStrings("/usr/bin/makensis", posix[1]);
}

test "a missing makensis fails with the install hints" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = std.process.Environ.Map.init(arena);
    try env.put("PATH", ".zig-cache/test-windows-nsis-no-makensis");
    try std.testing.expectError(error.MakensisNotFound, find(arena, std.testing.io, .{ .env_map = &env, .readRegistry = noRegistry }));
    try std.testing.expectError(error.MakensisNotFound, find(arena, std.testing.io, .{ .explicit = ".zig-cache/test-windows-nsis-no-makensis/makensis.exe", .readRegistry = noRegistry }));
    try std.testing.expect(std.mem.indexOf(u8, install_hints, "winget install NSIS.NSIS") != null);
    try std.testing.expect(std.mem.indexOf(u8, install_hints, "choco install nsis") != null);
    try std.testing.expect(std.mem.indexOf(u8, install_hints, "apt install nsis") != null);
    try std.testing.expect(std.mem.indexOf(u8, install_hints, "brew install makensis") != null);
}

test "makensis versions parse from -VERSION output" {
    try std.testing.expectEqual(Version{ .major = 3, .minor = 13 }, parseVersion("v3.13\r\n").?);
    try std.testing.expectEqual(Version{ .major = 3, .minor = 8 }, parseVersion("v3.08-3").?);
    try std.testing.expect(parseVersion("v3.10").?.atLeast(min_version));
    try std.testing.expect(!parseVersion("v3.07").?.atLeast(min_version));
    try std.testing.expect(!parseVersion("v2.51").?.atLeast(min_version));
    try std.testing.expect(parseVersion("makensis") == null);
    try std.testing.expect(parseVersion("") == null);
}

/// A 16x16 32-bit icon, enough for makensis to take as an icon.
fn testIcon(allocator: std.mem.Allocator) ![]u8 {
    const pixels = 16 * 16 * 4;
    const mask = 16 * 4;
    const image_size = 40 + pixels + mask;
    const bytes = try allocator.alloc(u8, 6 + 16 + image_size);
    @memset(bytes, 0);
    std.mem.writeInt(u16, bytes[2..4], 1, .little); // an icon
    std.mem.writeInt(u16, bytes[4..6], 1, .little); // with one image
    bytes[6] = 16;
    bytes[7] = 16;
    std.mem.writeInt(u16, bytes[10..12], 1, .little); // planes
    std.mem.writeInt(u16, bytes[12..14], 32, .little); // bits per pixel
    std.mem.writeInt(u32, bytes[14..18], image_size, .little);
    std.mem.writeInt(u32, bytes[18..22], 22, .little);
    const header = bytes[22..];
    std.mem.writeInt(u32, header[0..4], 40, .little);
    std.mem.writeInt(i32, header[4..8], 16, .little);
    std.mem.writeInt(i32, header[8..12], 32, .little); // colour and mask halves
    std.mem.writeInt(u16, header[12..14], 1, .little);
    std.mem.writeInt(u16, header[14..16], 32, .little);
    @memset(header[40 .. 40 + pixels], 0x80);
    return bytes;
}

test "makensis compiles the generated scripts (skipped without makensis 3.08+)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try std.testing.environ.createMap(arena);
    const makensis = makensis: {
        const list = try candidates(arena, .{ .env_map = &env });
        for (list) |path| {
            const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch continue;
            if (stat.kind != .file) continue;
            const found = makensisVersion(arena, io, path) orelse continue;
            if (found.atLeast(min_version)) break :makensis path;
        }
        // CI's Windows job has NSIS and must not skip.
        if (env.get("NATIVE_SDK_REQUIRE_MAKENSIS") != null) return error.MakensisNotFound;
        return error.SkipZigTest;
    };

    var cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-windows-nsis-compile";
    try cwd.deleteTree(io, root);
    defer cwd.deleteTree(io, root) catch {};
    try cwd.createDirPath(io, root ++ "/image/bin");
    try cwd.createDirPath(io, root ++ "/image/resources/empty");
    try cwd.writeFile(io, .{ .sub_path = root ++ "/image/bin/notes.exe", .data = "not an app" });
    try cwd.writeFile(io, .{ .sub_path = root ++ "/image/native-launcher.exe", .data = "not a launcher" });
    try cwd.writeFile(io, .{ .sub_path = root ++ "/image/native-install.json", .data = "{}" });
    try cwd.writeFile(io, .{ .sub_path = root ++ "/image/app-icon.ico", .data = try testIcon(arena) });
    try cwd.writeFile(io, .{ .sub_path = root ++ "/LICENSE.txt", .data = "\xEF\xBB\xBFLicense text, and 中文.\r\n" });
    try cwd.writeFile(io, .{ .sub_path = root ++ "/hooks.nsh", .data = "!macro NATIVE_HOOK_POSTINSTALL\n  DetailPrint \"post-install hook\"\n!macroend\n" });

    const cwd_path = try std.process.currentPathAlloc(io, arena);
    const base = try std.fs.path.join(arena, &.{ cwd_path, root });
    const image_dir = try std.fs.path.join(arena, &.{ base, "image" });
    const image = try collectImage(arena, io, image_dir);
    const both_languages = [_]*const Language{ &languages[0], &languages[1] };
    const zh = [_]*const Language{&languages[1]};
    const scripts = [_]Script{
        testScript(.{
            .host = Host.current(),
            .image_dir = image_dir,
            .image = image,
            .output_path = try std.fs.path.join(arena, &.{ base, "both-setup.exe" }),
            .install_mode = InstallMode.both,
            .license = try std.fs.path.join(arena, &.{ base, "LICENSE.txt" }),
            .hooks = try std.fs.path.join(arena, &.{ base, "hooks.nsh" }),
            .webview2 = Script.WebView2{ .min_version = "110.0.1587.40" },
            .languages = @as([]const *const Language, &both_languages),
        }),
        testScript(.{
            .host = Host.current(),
            .image_dir = image_dir,
            .image = image,
            .output_path = try std.fs.path.join(arena, &.{ base, "machine-setup.exe" }),
            .install_mode = InstallMode.per_machine,
            .arch = Arch.aarch64,
            .icon = @as(?[]const u8, null),
            .allow_change_directory = false,
            .desktop_shortcut = false,
            .run_after_finish = false,
            .languages = @as([]const *const Language, &zh),
        }),
        testScript(.{
            .host = Host.current(),
            .image_dir = image_dir,
            .image = image,
            .output_path = try std.fs.path.join(arena, &.{ base, "user-setup.exe" }),
            .webview2 = Script.WebView2{},
            .publisher = "",
        }),
    };
    for (scripts) |script| {
        try compile(arena, io, makensis, script, base);
        const stat = try cwd.statFile(io, script.output_path, .{});
        try std.testing.expect(stat.size > 0);
    }
}
