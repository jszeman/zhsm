const std = @import("std");
const Io = std.Io;
const builtin = @import("builtin");
const log = std.log.scoped(.server);

/// Windows Win32 declarations for the classic "common item dialog"
/// (GetOpenFileNameW). Doing this in-process via the real Win32 API
/// avoids all the foreground/focus flakiness of shelling out to
/// PowerShell + WinForms.
const win = struct {
    const windows = std.os.windows;

    const WS_EX_TOPMOST: windows.DWORD = 0x00000008;

    const OFN_FILEMUSTEXIST: windows.DWORD = 0x00001000;
    const OFN_PATHMUSTEXIST: windows.DWORD = 0x00000800;
    const OFN_HIDEREADONLY: windows.DWORD = 0x00000004;
    const OFN_NOCHANGEDIR: windows.DWORD = 0x00000008;
    const OFN_OVERWRITEPROMPT: windows.DWORD = 0x00000002;

    const OPENFILENAMEW = extern struct {
        lStructSize: windows.DWORD = @sizeOf(OPENFILENAMEW),
        hwndOwner: ?windows.HWND = null,
        hInstance: ?windows.HINSTANCE = null,
        lpstrFilter: ?[*:0]const u16 = null,
        lpstrCustomFilter: ?[*:0]u16 = null,
        nMaxCustFilter: windows.DWORD = 0,
        nFilterIndex: windows.DWORD = 0,
        lpstrFile: [*:0]u16,
        nMaxFile: windows.DWORD,
        lpstrFileTitle: ?[*:0]u16 = null,
        nMaxFileTitle: windows.DWORD = 0,
        lpstrInitialDir: ?[*:0]const u16 = null,
        lpstrTitle: ?[*:0]const u16 = null,
        Flags: windows.DWORD = 0,
        nFileOffset: u16 = 0,
        nFileExtension: u16 = 0,
        lpstrDefExt: ?[*:0]const u16 = null,
        lCustData: windows.LPARAM = 0,
        lpfnHook: ?*anyopaque = null,
        lpTemplateName: ?[*:0]const u16 = null,
        pvReserved: ?*anyopaque = null,
        dwReserved: windows.DWORD = 0,
        FlagsEx: windows.DWORD = 0,
    };

    extern "comdlg32" fn GetOpenFileNameW(ofn: *OPENFILENAMEW) callconv(.winapi) windows.BOOL;
    extern "comdlg32" fn GetSaveFileNameW(ofn: *OPENFILENAMEW) callconv(.winapi) windows.BOOL;
    extern "comdlg32" fn CommDlgExtendedError() callconv(.winapi) windows.DWORD;

    extern "user32" fn CreateWindowExW(
        dwExStyle: windows.DWORD,
        lpClassName: ?[*:0]const u16,
        lpWindowName: ?[*:0]const u16,
        dwStyle: windows.DWORD,
        x: i32,
        y: i32,
        nWidth: i32,
        nHeight: i32,
        hWndParent: ?windows.HWND,
        hMenu: ?windows.HMENU,
        hInstance: ?windows.HINSTANCE,
        lpParam: ?*anyopaque,
    ) callconv(.winapi) ?windows.HWND;
    extern "user32" fn DestroyWindow(hWnd: windows.HWND) callconv(.winapi) windows.BOOL;
    extern "user32" fn SetForegroundWindow(hWnd: windows.HWND) callconv(.winapi) windows.BOOL;

    extern "kernel32" fn GetModuleHandleW(lpModuleName: ?[*:0]const u16) callconv(.winapi) ?windows.HINSTANCE;

    fn w(comptime s: []const u8) [*:0]const u16 {
        return std.unicode.utf8ToUtf16LeStringLiteral(s);
    }
};

const Dialog = enum { open, save_drawing };

/// Opens the classic Win32 "Open" or "Save As" file dialog and returns the
/// chosen absolute path, or null if the user canceled. Runs in-process (no
/// subprocess), so it doesn't have PowerShell's foreground/focus issues.
fn pickFileWindows(arena: std.mem.Allocator, dialog: Dialog) !?[]const u8 {
    const module = win.GetModuleHandleW(null);

    // Give the dialog a real, TopMost owner window so Windows reliably
    // brings it to the foreground instead of opening it behind whatever
    // window currently has focus (the browser, in our case).
    const owner = win.CreateWindowExW(
        win.WS_EX_TOPMOST,
        win.w("STATIC"),
        win.w(""),
        0, // no WS_VISIBLE - the window itself stays invisible
        0,
        0,
        0,
        0,
        null,
        null,
        module,
        null,
    );
    defer {
        if (owner) |hwnd| _ = win.DestroyWindow(hwnd);
        if (owner) |hwnd| _ = win.SetForegroundWindow(hwnd);
    }

    var file_buf: [32768:0]u16 = [_:0]u16{0} ** 32768;

    var ofn: win.OPENFILENAMEW = switch (dialog) {
        .open => .{
            .hwndOwner = owner,
            .hInstance = module,
            .lpstrFile = &file_buf,
            .nMaxFile = file_buf.len,
            .lpstrTitle = win.w("Select a file"),
            .Flags = win.OFN_FILEMUSTEXIST | win.OFN_PATHMUSTEXIST | win.OFN_NOCHANGEDIR | win.OFN_HIDEREADONLY,
        },
        .save_drawing => .{
            .hwndOwner = owner,
            .hInstance = module,
            .lpstrFilter = win.w("State chart (*.html)\x00*.html\x00All files\x00*.*\x00"),
            .nFilterIndex = 1,
            .lpstrFile = &file_buf,
            .nMaxFile = file_buf.len,
            .lpstrTitle = win.w("Save state machine drawing"),
            .lpstrDefExt = win.w("html"),
            .Flags = win.OFN_OVERWRITEPROMPT | win.OFN_PATHMUSTEXIST | win.OFN_NOCHANGEDIR | win.OFN_HIDEREADONLY,
        },
    };

    const ok = switch (dialog) {
        .open => win.GetOpenFileNameW(&ofn),
        .save_drawing => win.GetSaveFileNameW(&ofn),
    };
    if (ok == std.os.windows.BOOL.FALSE) {
        const err_code = win.CommDlgExtendedError();
        if (err_code != 0) {
            log.warn("file dialog failed, CommDlgExtendedError = {d}", .{err_code});
        }
        return null; // user canceled, or a real failure - either way, nothing picked
    }

    const path_u16 = std.mem.sliceTo(&file_buf, 0);
    return try std.unicode.utf16LeToUtf8Alloc(arena, path_u16);
}

/// Shells out to the OS-native "open file" dialog and returns the chosen
/// absolute path, or null if the user canceled. Blocks the calling task
/// until the dialog is closed, which is fine for a local, single-user tool.
pub fn pickFileNative(io: Io, arena: std.mem.Allocator) !?[]const u8 {
    return runDialog(io, arena, .open);
}

/// Like pickFileNative, but a "Save As" dialog for a drawing .html file.
/// Asks before overwriting an existing file.
pub fn saveFileNative(io: Io, arena: std.mem.Allocator) !?[]const u8 {
    return runDialog(io, arena, .save_drawing);
}

fn runDialog(io: Io, arena: std.mem.Allocator, dialog: Dialog) !?[]const u8 {
    if (builtin.os.tag == .windows) return pickFileWindows(arena, dialog);

    const argv: []const []const u8 = switch (builtin.os.tag) {
        .macos => switch (dialog) {
            .open => &.{
                "osascript",
                "-e",
                "try\n  POSIX path of (choose file)\non error\n  \"\"\nend try",
            },
            .save_drawing => &.{
                "osascript",
                "-e",
                "try\n  POSIX path of (choose file name with prompt \"Save state machine drawing\" default name \"drawing.html\")\non error\n  \"\"\nend try",
            },
        },
        .linux => switch (dialog) {
            .open => &.{ "zenity", "--file-selection", "--title=Select a file" },
            .save_drawing => &.{ "zenity", "--file-selection", "--save", "--confirm-overwrite", "--title=Save state machine drawing", "--file-filter=*.html" },
        },
        else => return error.UnsupportedPlatform,
    };

    var proc = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });

    const stdout_file = proc.stdout orelse return error.NoStdoutPipe;
    const raw = try readAllFromFile(io, stdout_file, arena);
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");

    // If nothing came back on stdout, surface whatever the process wrote
    // to stderr so failures (missing tool, STA errors, etc.) are visible
    // in the server log instead of silently looking like a cancel.
    if (trimmed.len == 0) {
        if (proc.stderr) |stderr_file| {
            const err_text = readAllFromFile(io, stderr_file, arena) catch "";
            const err_trimmed = std.mem.trim(u8, err_text, " \t\r\n");
            if (err_trimmed.len > 0) log.warn("file-picker stderr:\n{s}", .{err_trimmed});
        }
    }

    _ = proc.wait(io) catch |err| {
        log.warn("failed waiting for file-picker process: {t}", .{err});
    };

    if (trimmed.len == 0) return null;
    return try arena.dupe(u8, trimmed);
}

/// Reads a whole pipe/file to EOF, regardless of whether the final line
/// ends with a newline. Used to slurp a child process's stdout/stderr.
fn readAllFromFile(io: Io, file: Io.File, arena: std.mem.Allocator) ![]const u8 {
    var buf: [4096]u8 = undefined;
    var file_reader = file.reader(io, &buf);
    const rif = &file_reader.interface;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);

    while (true) {
        const chunk = rif.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => {
                // Whatever's left in the buffer with no trailing '\n'.
                const tail = rif.take(rif.end - rif.seek) catch "";
                if (tail.len > 0) try out.appendSlice(arena, tail);
                break;
            },
            error.StreamTooLong => return err,
            error.ReadFailed => return file_reader.err.?,
        };
        try out.appendSlice(arena, chunk);
    }

    return out.toOwnedSlice(arena);
}
