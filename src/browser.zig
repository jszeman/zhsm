//! Opening the editor in a browser window.
//!
//! The editor opens in Chrome's or Edge's app mode (`--app=URL`): a window
//! without tabs or an address bar, with its own taskbar button and the
//! page's icon, like the Python version's Eel window. Without either
//! browser, the default browser opens the address in a tab.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const log = std.log.scoped(.server);

/// The browsers tried for app mode, in order. On Windows these are the
/// names registered under "App Paths", which ShellExecute finds without a
/// full path.
const app_browsers = switch (builtin.os.tag) {
    .windows => [_][]const u8{ "chrome", "msedge" },
    .macos => [_][]const u8{ "Google Chrome", "Microsoft Edge", "Chromium" },
    else => [_][]const u8{ "google-chrome", "google-chrome-stable", "chromium", "chromium-browser", "microsoft-edge" },
};

/// Open `url` in a new app-mode window, or in the default browser if no
/// app-mode browser is found. Returns without waiting for the browser.
pub fn open(io: Io, arena: std.mem.Allocator, url: []const u8) void {
    const result = if (builtin.os.tag == .windows) openWindows(arena, url) else openPosix(io, arena, url);
    result catch |err| log.err("could not open a browser ({t}); open {s} in one", .{ err, url });
}

const win = struct {
    const windows = std.os.windows;
    const SEE_MASK_NOASYNC = 0x00000100;
    const SEE_MASK_FLAG_NO_UI = 0x00000400;
    const SW_SHOWNORMAL = 1;

    const SHELLEXECUTEINFOW = extern struct {
        cbSize: windows.DWORD = @sizeOf(SHELLEXECUTEINFOW),
        fMask: windows.ULONG = SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI,
        hwnd: ?windows.HWND = null,
        lpVerb: ?[*:0]const u16 = null,
        lpFile: [*:0]const u16,
        lpParameters: ?[*:0]const u16 = null,
        lpDirectory: ?[*:0]const u16 = null,
        nShow: c_int = SW_SHOWNORMAL,
        hInstApp: ?windows.HINSTANCE = null,
        lpIDList: ?*anyopaque = null,
        lpClass: ?[*:0]const u16 = null,
        hkeyClass: ?*anyopaque = null,
        dwHotKey: windows.DWORD = 0,
        hIconOrMonitor: ?*anyopaque = null,
        hProcess: ?windows.HANDLE = null,
    };
    extern "shell32" fn ShellExecuteExW(info: *SHELLEXECUTEINFOW) callconv(.winapi) windows.BOOL;

    /// Run `file` (a program or a URL) without an error dialog if it is not
    /// found.
    fn shellExecute(arena: std.mem.Allocator, file: []const u8, params: ?[]const u8) !bool {
        var info: SHELLEXECUTEINFOW = .{
            .lpFile = try std.unicode.utf8ToUtf16LeAllocZ(arena, file),
            .lpParameters = if (params) |p| try std.unicode.utf8ToUtf16LeAllocZ(arena, p) else null,
        };
        return ShellExecuteExW(&info).toBool();
    }
};

fn openWindows(arena: std.mem.Allocator, url: []const u8) !void {
    const params = try std.fmt.allocPrint(arena, "--app={s}", .{url});
    for (app_browsers) |browser| {
        if (try win.shellExecute(arena, browser, params)) {
            log.info("opened the editor in {s}", .{browser});
            return;
        }
    }
    if (!try win.shellExecute(arena, url, null)) return error.NoBrowser;
    log.info("opened the editor in the default browser", .{});
}

fn openPosix(io: Io, arena: std.mem.Allocator, url: []const u8) !void {
    // A shell picks the first browser installed and starts it in the
    // background, so this returns right away even if the browser keeps
    // running.
    var script: std.ArrayList(u8) = .empty;
    for (app_browsers) |browser| {
        if (builtin.os.tag == .macos) {
            try script.print(arena, "if open -Ra '{s}' 2>/dev/null; then open -na '{s}' --args --app=\"$1\"; ", .{ browser, browser });
        } else {
            try script.print(arena, "if command -v {s} >/dev/null; then {s} --app=\"$1\" & ", .{ browser, browser });
        }
        try script.appendSlice(arena, "el");
    }
    try script.appendSlice(arena, if (builtin.os.tag == .macos) "se open \"$1\"; fi" else "se xdg-open \"$1\" & fi");

    var proc = try std.process.spawn(io, .{
        .argv = &.{ "sh", "-c", script.items, "sh", url },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    _ = try proc.wait(io);
}
