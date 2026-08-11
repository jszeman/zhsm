const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const log = std.log.scoped(.server);

const LISTEN_ADDR = "0.0.0.0";
const LISTEN_PORT = 8080;

/// Folder to serve, relative to the process's current working directory.
/// Everything under here (including subfolders) is served as-is.
const ROOT_DIR = "public";

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    // Fail fast with a clear message if the root directory is missing.
    {
        var root = Io.Dir.cwd().openDir(io, ROOT_DIR, .{}) catch |err| {
            log.err("could not open root directory \"{s}\": {t}", .{ ROOT_DIR, err });
            return err;
        };
        root.close(io);
    }

    const addr = try Io.net.IpAddress.parseIp4(LISTEN_ADDR, LISTEN_PORT);
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);

    log.info("Serving \"{s}\" on http://{s}:{d}", .{ ROOT_DIR, LISTEN_ADDR, LISTEN_PORT });

    // Each connection is handled as its own async task so multiple
    // clients can be served concurrently.
    var group: Io.Group = .init;
    defer group.cancel(io);

    while (true) {
        const stream = server.accept(io) catch |err| {
            log.err("accept() failed: {t}", .{err});
            continue;
        };
        group.async(io, handleConnection, .{ io, gpa, stream });
    }
}

fn handleConnection(io: Io, gpa: std.mem.Allocator, stream_in: Io.net.Stream) void {
    var stream = stream_in;
    defer stream.close(io);

    var read_buffer: [4096]u8 = undefined;
    var write_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    var writer = stream.writer(io, &write_buffer);

    var http_server = std.http.Server.init(&reader.interface, &writer.interface);

    // Keep-alive loop: serve requests on this connection until the
    // client disconnects or asks us to close it.
    while (true) {
        var req = http_server.receiveHead() catch |err| switch (err) {
            error.HttpConnectionClosing => return,
            else => return,
        };

        const target_path = if (std.mem.indexOfScalar(u8, req.head.target, '?')) |i|
            req.head.target[0..i]
        else
            req.head.target;

        const result = if (std.mem.eql(u8, target_path, "/api/pick-file"))
            handlePickFile(io, gpa, &req)
        else
            serveFile(io, gpa, &req);

        result catch |err| {
            log.err("failed to serve \"{s}\": {t}", .{ req.head.target, err });
            req.respond("500 Internal Server Error", .{ .status = .internal_server_error }) catch return;
        };

        if (!req.head.keep_alive) return;
    }
}

fn serveFile(io: Io, gpa: std.mem.Allocator, req: *std.http.Server.Request) !void {
    // Arena so every temporary allocation for this one request (decoded
    // path, joined paths, file contents) gets freed together at the end.
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (req.head.method != .GET and req.head.method != .HEAD) {
        try req.respond("405 Method Not Allowed", .{
            .status = .method_not_allowed,
            .extra_headers = &.{.{ .name = "allow", .value = "GET, HEAD" }},
        });
        return;
    }

    const rel_path = sanitizePath(arena, req.head.target) catch {
        try req.respond("400 Bad Request", .{ .status = .bad_request });
        return;
    };

    var root = try Io.Dir.cwd().openDir(io, ROOT_DIR, .{});
    defer root.close(io);

    const contents = readRequestedFile(io, arena, root, rel_path) catch |err| switch (err) {
        error.FileNotFound, error.IsDir => {
            try req.respond("404 Not Found", .{ .status = .not_found });
            return;
        },
        error.AccessDenied => {
            try req.respond("403 Forbidden", .{ .status = .forbidden });
            return;
        },
        else => return err,
    };

    try req.respond(contents, .{
        .status = .ok,
        .extra_headers = &.{.{ .name = "content-type", .value = contentTypeFor(rel_path) }},
    });
}

/// GET /api/pick-file - opens a native OS "open file" dialog on the
/// machine running the server, reads whatever file the user picked, and
/// streams it back to the browser. Responds 204 with no body if the user
/// cancels the dialog.
fn handlePickFile(io: Io, gpa: std.mem.Allocator, req: *std.http.Server.Request) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (req.head.method != .GET) {
        try req.respond("405 Method Not Allowed", .{
            .status = .method_not_allowed,
            .extra_headers = &.{.{ .name = "allow", .value = "GET" }},
        });
        return;
    }

    const picked_path = pickFileNative(io, arena) catch |err| {
        log.err("failed to launch file dialog: {t}", .{err});
        try req.respond("Failed to open file dialog", .{ .status = .internal_server_error });
        return;
    };

    const path = picked_path orelse {
        // User closed/canceled the dialog - nothing to send back.
        try req.respond("", .{ .status = .no_content });
        return;
    };

    const contents = Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch |err| {
        log.err("failed to read picked file \"{s}\": {t}", .{ path, err });
        try req.respond("Could not read the selected file", .{ .status = .internal_server_error });
        return;
    };

    const basename = std.fs.path.basename(path);
    const encoded_name = try percentEncode(arena, basename);

    try req.respond(contents, .{
        .status = .ok,
        .extra_headers = &.{
            .{ .name = "content-type", .value = contentTypeFor(path) },
            // Browsers/headers must be ASCII, so the filename travels
            // percent-encoded; decode it on the JS side.
            .{ .name = "x-file-name", .value = encoded_name },
        },
    });
}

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

/// Opens the classic Win32 "Open" file dialog and returns the chosen
/// absolute path, or null if the user canceled. Runs in-process (no
/// subprocess), so it doesn't have PowerShell's foreground/focus issues.
fn pickFileWindows(arena: std.mem.Allocator) !?[]const u8 {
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

    var ofn: win.OPENFILENAMEW = .{
        .hwndOwner = owner,
        .hInstance = module,
        .lpstrFile = &file_buf,
        .nMaxFile = file_buf.len,
        .lpstrTitle = win.w("Select a file"),
        .Flags = win.OFN_FILEMUSTEXIST | win.OFN_PATHMUSTEXIST | win.OFN_NOCHANGEDIR | win.OFN_HIDEREADONLY,
    };

    if (win.GetOpenFileNameW(&ofn) == std.os.windows.BOOL.FALSE) {
        const err_code = win.CommDlgExtendedError();
        if (err_code != 0) {
            log.warn("GetOpenFileNameW failed, CommDlgExtendedError = {d}", .{err_code});
        }
        return null; // user canceled, or a real failure - either way, nothing picked
    }

    const path_u16 = std.mem.sliceTo(&file_buf, 0);
    return try std.unicode.utf16LeToUtf8Alloc(arena, path_u16);
}

/// Shells out to the OS-native "open file" dialog and returns the chosen
/// absolute path, or null if the user canceled. Blocks the calling task
/// until the dialog is closed, which is fine for a local, single-user tool.
fn pickFileNative(io: Io, arena: std.mem.Allocator) !?[]const u8 {
    if (builtin.os.tag == .windows) return pickFileWindows(arena);

    const argv: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{
            "osascript",
            "-e",
            "try\n  POSIX path of (choose file)\non error\n  \"\"\nend try",
        },
        .linux => &.{ "zenity", "--file-selection", "--title=Select a file" },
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

fn percentEncode(allocator: std.mem.Allocator, input: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const hex = "0123456789ABCDEF";
    for (input) |c| {
        const is_unreserved = std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~';
        if (is_unreserved) {
            try out.append(allocator, c);
        } else {
            try out.append(allocator, '%');
            try out.append(allocator, hex[c >> 4]);
            try out.append(allocator, hex[c & 0xF]);
        }
    }

    return out.toOwnedSlice(allocator);
}

/// Reads `rel_path` under `root`. If it turns out to be a directory,
/// falls back to `rel_path/index.html`.
fn readRequestedFile(io: Io, arena: std.mem.Allocator, root: Io.Dir, rel_path: []const u8) ![]u8 {
    return root.readFileAlloc(io, rel_path, arena, .unlimited) catch |err| switch (err) {
        error.IsDir => {
            const index_path = try std.fs.path.join(arena, &.{ rel_path, "index.html" });
            return root.readFileAlloc(io, index_path, arena, .unlimited);
        },
        else => return err,
    };
}

/// Turns a raw request target ("/foo/bar%20baz.html?x=1") into a safe,
/// relative filesystem path ("foo/bar baz.html"). Rejects ".." segments
/// so requests can't escape ROOT_DIR.
fn sanitizePath(allocator: std.mem.Allocator, target: []const u8) ![]const u8 {
    var path = target;
    if (std.mem.indexOfScalar(u8, path, '?')) |i| path = path[0..i];
    if (std.mem.indexOfScalar(u8, path, '#')) |i| path = path[0..i];

    const decoded = try percentDecode(allocator, path);

    var rel = decoded;
    while (rel.len > 0 and rel[0] == '/') rel = rel[1..];
    if (rel.len == 0) return "index.html";

    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.InvalidPath;
    }

    return rel;
}

fn percentDecode(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        const c = input[i];
        if (c == '%' and i + 2 < input.len) {
            const byte = std.fmt.parseInt(u8, input[i + 1 .. i + 3], 16) catch {
                try out.append(allocator, c);
                continue;
            };
            try out.append(allocator, byte);
            i += 2;
        } else if (c == '+') {
            try out.append(allocator, ' ');
        } else {
            try out.append(allocator, c);
        }
    }

    return out.toOwnedSlice(allocator);
}

fn contentTypeFor(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    if (std.mem.eql(u8, ext, ".html") or std.mem.eql(u8, ext, ".htm")) return "text/html; charset=utf-8";
    if (std.mem.eql(u8, ext, ".css")) return "text/css; charset=utf-8";
    if (std.mem.eql(u8, ext, ".js") or std.mem.eql(u8, ext, ".mjs")) return "text/javascript; charset=utf-8";
    if (std.mem.eql(u8, ext, ".json")) return "application/json; charset=utf-8";
    if (std.mem.eql(u8, ext, ".png")) return "image/png";
    if (std.mem.eql(u8, ext, ".jpg") or std.mem.eql(u8, ext, ".jpeg")) return "image/jpeg";
    if (std.mem.eql(u8, ext, ".gif")) return "image/gif";
    if (std.mem.eql(u8, ext, ".svg")) return "image/svg+xml";
    if (std.mem.eql(u8, ext, ".ico")) return "image/x-icon";
    if (std.mem.eql(u8, ext, ".txt")) return "text/plain; charset=utf-8";
    if (std.mem.eql(u8, ext, ".wasm")) return "application/wasm";
    if (std.mem.eql(u8, ext, ".pdf")) return "application/pdf";
    return "application/octet-stream";
}
