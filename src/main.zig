const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const log = std.log.scoped(.server);

const ui = @import("ui.zig");
const project = @import("project.zig");
const cli = @import("cli.zig");
const browser = @import("browser.zig");
/// The editor's web frontend (public/), embedded by build.zig.
const public_files = @import("public_files");
/// The package version (build.zig.zon), passed in by build.zig.
const version = @import("build_options").version;

test {
    _ = project;
    _ = cli;
    _ = @import("templates.zig");
}

const MAX_CODEGEN_BODY_SIZE = 10 * 1024 * 1024; // 10 MiB

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);
    var msg: []const u8 = "";
    const command = cli.parse(arena, args[1..], &msg) catch |err| switch (err) {
        error.Usage => {
            std.debug.print("error: {s}\n\n{s}", .{ msg, cli.usage });
            std.process.exit(2);
        },
        else => return err,
    };

    var out_buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &out_buf);

    switch (command) {
        .help => {
            try stdout.interface.writeAll(cli.usage);
            try stdout.interface.flush();
        },
        .gen => |gen| {
            if (!try cli.runGen(io, arena, gen, &stdout.interface)) std.process.exit(1);
        },
        .serve => |options| try serve(io, init.gpa, options),
    }
}

fn serve(io: Io, gpa: std.mem.Allocator, options: cli.Serve) !void {
    // Fail fast with a clear message if the --public directory is missing.
    if (options.public_dir) |dir| {
        var root = Io.Dir.cwd().openDir(io, dir, .{}) catch |err| {
            log.err("could not open public directory \"{s}\": {t}", .{ dir, err });
            return err;
        };
        root.close(io);
    }

    const addr = Io.net.IpAddress.parseIp4(options.host, options.port) catch |err| {
        log.err("invalid host address \"{s}\": {t}", .{ options.host, err });
        return err;
    };
    // Two editors on one port would share its connections at random, so a
    // page could save through either of them. On Windows, std (Zig 0.16)
    // binds listening sockets in a shared mode, so listen() succeeds even
    // when the port is taken; check the port with Winsock first.
    if (builtin.os.tag == .windows and windowsPortTaken(addr)) portInUse(io, gpa, options);

    // On POSIX, SO_REUSEADDR only lets a restart bind while old connections
    // linger in TIME_WAIT; it doesn't let two servers share the port.
    var server = addr.listen(io, .{ .reuse_address = builtin.os.tag != .windows }) catch |err| switch (err) {
        error.AddressInUse => portInUse(io, gpa, options),
        else => return err,
    };
    defer server.deinit(io);

    log.info("zhsm {s}: serving {s} on http://{s}:{d}", .{ version, options.public_dir orelse "the built-in editor", options.host, options.port });
    if (options.open_browser) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        browser.open(io, arena.allocator(), try editorUrl(arena.allocator(), options));
    }

    // Each connection is handled as its own async task so multiple
    // clients can be served concurrently.
    var group: Io.Group = .init;
    defer group.cancel(io);

    while (true) {
        const stream = server.accept(io) catch |err| {
            log.err("accept() failed: {t}", .{err});
            continue;
        };
        group.async(io, handleConnection, .{ io, gpa, options.public_dir, stream });
    }
}

/// The Winsock functions that std (Zig 0.16) has no wrapper for.
const ws = struct {
    const SOCKET = usize;
    const INVALID_SOCKET: SOCKET = ~@as(SOCKET, 0);
    const AF_INET = 2;
    const SOCK_STREAM = 1;
    const IPPROTO_TCP = 6;
    const SOL_SOCKET = 0xffff;
    const SO_EXCLUSIVEADDRUSE: i32 = ~@as(i32, 4);
    const SO_SNDTIMEO = 0x1005;
    const SO_RCVTIMEO = 0x1006;
    const WSAEADDRINUSE = 10048;
    const sockaddr_in = extern struct {
        family: u16 = AF_INET,
        port: u16, // big-endian
        addr: [4]u8,
        zero: [8]u8 = @splat(0),
    };
    extern "ws2_32" fn WSAStartup(requested: u16, data: *[512]u8) callconv(.winapi) i32;
    extern "ws2_32" fn socket(af: i32, kind: i32, protocol: i32) callconv(.winapi) SOCKET;
    extern "ws2_32" fn setsockopt(s: SOCKET, level: i32, name: i32, value: *const anyopaque, len: i32) callconv(.winapi) i32;
    extern "ws2_32" fn bind(s: SOCKET, name: *const sockaddr_in, len: i32) callconv(.winapi) i32;
    extern "ws2_32" fn closesocket(s: SOCKET) callconv(.winapi) i32;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;
    extern "ws2_32" fn connect(s: SOCKET, name: *const sockaddr_in, len: i32) callconv(.winapi) i32;
    extern "ws2_32" fn send(s: SOCKET, buf: [*]const u8, len: i32, flags: i32) callconv(.winapi) i32;
    extern "ws2_32" fn recv(s: SOCKET, buf: [*]u8, len: i32, flags: i32) callconv(.winapi) i32;
};

/// Whether something on this computer already has the port of `addr`: an
/// exclusive bind (SO_EXCLUSIVEADDRUSE) fails then, even against a socket
/// bound in std's shared mode. The probe socket is closed right away.
fn windowsPortTaken(addr: Io.net.IpAddress) bool {
    if (addr != .ip4) return false;
    var data: [512]u8 align(8) = undefined;
    if (ws.WSAStartup(0x0202, &data) != 0) return false;
    const s = ws.socket(ws.AF_INET, ws.SOCK_STREAM, ws.IPPROTO_TCP);
    if (s == ws.INVALID_SOCKET) return false;
    defer _ = ws.closesocket(s);
    const one: i32 = 1;
    if (ws.setsockopt(s, ws.SOL_SOCKET, ws.SO_EXCLUSIVEADDRUSE, &one, @sizeOf(i32)) != 0) return false;
    const sa: ws.sockaddr_in = .{
        .port = std.mem.nativeToBig(u16, addr.ip4.port),
        .addr = addr.ip4.bytes,
    };
    if (ws.bind(s, &sa, @sizeOf(ws.sockaddr_in)) == 0) return false;
    return ws.WSAGetLastError() == ws.WSAEADDRINUSE;
}

/// The editor's address for a browser on this computer.
fn editorUrl(arena: std.mem.Allocator, options: cli.Serve) ![]const u8 {
    return std.fmt.allocPrint(arena, "http://{s}:{d}/", .{ localHost(options), options.port });
}

/// The address to reach the server from this computer: a server listening
/// on all interfaces (0.0.0.0) is reached on the loopback address.
fn localHost(options: cli.Serve) []const u8 {
    return if (std.mem.eql(u8, options.host, "0.0.0.0")) "127.0.0.1" else options.host;
}

/// The port is taken. If a zhsm is serving on it, open another editor
/// window on that one (unless --server-only) and exit; otherwise fail.
fn portInUse(io: Io, gpa: std.mem.Allocator, options: cli.Serve) noreturn {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    const a = arena.allocator();
    if (runningVersion(io, a, options)) |running| {
        if (options.open_browser) {
            log.info("zhsm {s} is already running on port {d}; opening another editor window", .{ running, options.port });
            browser.open(io, a, editorUrl(a, options) catch std.process.exit(1));
            std.process.exit(0);
        }
        log.err("zhsm {s} is already running on http://{s}:{d}; " ++
            "start this one with another --port", .{ running, options.host, options.port });
        std.process.exit(1);
    }
    log.err("port {d} is already in use by another program; start zhsm with another --port", .{options.port});
    std.process.exit(1);
}

/// The version of the zhsm serving on the port, or null if no zhsm
/// answers there within a few seconds.
fn runningVersion(io: Io, arena: std.mem.Allocator, options: cli.Serve) ?[]const u8 {
    const host = localHost(options);
    const request = std.fmt.allocPrint(arena, "GET /api/version HTTP/1.0\r\nHost: {s}:{d}\r\n\r\n", .{ host, options.port }) catch return null;
    var buf: [1024]u8 = undefined;
    const n = httpExchange(io, host, options.port, request, &buf) catch |err| {
        log.debug("no zhsm on port {d}: {t}", .{ options.port, err });
        return null;
    };
    // The body is {"version":"0.0.1"}.
    const reply = buf[0..n];
    if (!std.mem.startsWith(u8, reply, "HTTP/1.") or std.mem.indexOf(u8, reply, " 200 ") == null) return null;
    const key = "{\"version\":\"";
    const start = (std.mem.indexOf(u8, reply, key) orelse return null) + key.len;
    const end = std.mem.indexOfScalarPos(u8, reply, start, '"') orelse return null;
    return arena.dupe(u8, reply[start..end]) catch null;
}

/// Send `request` to host:port and read the reply into `buf` until the
/// server closes the connection or `buf` is full. Returns the length read.
fn httpExchange(io: Io, host: []const u8, port: u16, request: []const u8, buf: []u8) !usize {
    const addr = try Io.net.IpAddress.parseIp4(host, port);
    if (builtin.os.tag == .windows) {
        // std's receive has no timeout on Windows (Zig 0.16), and a program
        // that holds the port but never answers must not hang zhsm.
        var data: [512]u8 align(8) = undefined;
        if (ws.WSAStartup(0x0202, &data) != 0) return error.NetworkDown;
        const s = ws.socket(ws.AF_INET, ws.SOCK_STREAM, ws.IPPROTO_TCP);
        if (s == ws.INVALID_SOCKET) return error.NetworkDown;
        defer _ = ws.closesocket(s);
        const timeout_ms: u32 = 3000;
        _ = ws.setsockopt(s, ws.SOL_SOCKET, ws.SO_RCVTIMEO, &timeout_ms, @sizeOf(u32));
        _ = ws.setsockopt(s, ws.SOL_SOCKET, ws.SO_SNDTIMEO, &timeout_ms, @sizeOf(u32));
        const sa: ws.sockaddr_in = .{ .port = std.mem.nativeToBig(u16, port), .addr = addr.ip4.bytes };
        if (ws.connect(s, &sa, @sizeOf(ws.sockaddr_in)) != 0) return error.ConnectionRefused;
        if (ws.send(s, request.ptr, @intCast(request.len), 0) != request.len) return error.WriteFailed;
        var n: usize = 0;
        while (n < buf.len) {
            const got = ws.recv(s, buf[n..].ptr, @intCast(buf.len - n), 0);
            if (got < 0) return error.ReadFailed;
            if (got == 0) break;
            n += @intCast(got);
        }
        return n;
    }

    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var wbuf: [256]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    try writer.interface.writeAll(request);
    try writer.interface.flush();
    var n: usize = 0;
    while (n < buf.len) {
        const msg = try stream.socket.receiveTimeout(io, buf[n..], .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } });
        if (msg.data.len == 0) break;
        n += msg.data.len;
    }
    return n;
}

fn handleConnection(io: Io, gpa: std.mem.Allocator, public_dir: ?[]const u8, stream_in: Io.net.Stream) void {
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
        else if (std.mem.eql(u8, target_path, "/api/codegen"))
            handleCodegen(io, gpa, &req)
        else if (std.mem.eql(u8, target_path, "/api/save"))
            handleSave(io, gpa, &req, public_dir)
        else if (std.mem.eql(u8, target_path, "/api/version"))
            req.respond("{\"version\":\"" ++ version ++ "\"}", .{
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            })
        else
            serveFile(io, gpa, &req, public_dir);

        result catch |err| {
            log.err("failed to serve \"{s}\": {t}", .{ req.head.target, err });
            req.respond("500 Internal Server Error", .{ .status = .internal_server_error }) catch return;
        };

        if (!req.head.keep_alive) return;
    }
}

/// POST /api/codegen - runs the code generation jobs of the project of
/// `path` with the GUI's drawing. The body is {"path": ..., "data": ...}.
/// Responds with a CodegenReport as JSON: 200 if every job succeeded,
/// otherwise 422.
fn handleCodegen(io: std.Io, gpa: std.mem.Allocator, req: *std.http.Server.Request) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (req.head.method != .POST) {
        try req.respond("405 Method Not Allowed", .{
            .status = .method_not_allowed,
            .extra_headers = &.{.{ .name = "allow", .value = "POST" }},
        });
        return;
    }

    const body = try readJsonBody(arena, req) orelse return;
    const path = if (body == .object) body.object.get("path") else null;
    const drawing = if (body == .object) body.object.get("data") else null;
    if (path == null or path.? != .string or drawing == null) {
        try req.respond("400 Bad Request: expected {\"path\": ..., \"data\": ...}", .{ .status = .bad_request });
        return;
    }

    const report = runCodegen(io, arena, path.?.string, drawing.?) catch |err| {
        log.err("codegen failed: {t}", .{err});
        try req.respond("500 Internal Server Error: codegen failed", .{ .status = .internal_server_error });
        return;
    };
    log.info("codegen for {s}:\n{s}", .{ path.?.string, try report.text(arena) });

    try req.respond(try std.json.Stringify.valueAlloc(arena, report, .{}), .{
        .status = if (report.ok) .ok else .unprocessable_entity,
        .extra_headers = &.{.{ .name = "content-type", .value = "application/json; charset=utf-8" }},
    });
}

/// Read and parse a JSON request body. Responds with an error and returns
/// null if the body is missing, too large or not JSON.
fn readJsonBody(arena: std.mem.Allocator, req: *std.http.Server.Request) !?std.json.Value {
    // Buffer for the HTTP body-framing machinery (chunked/content-length
    // bookkeeping) - not a size cap on the body itself, that's enforced
    // below via the `.limited(...)` passed to allocRemaining.
    var body_framing_buf: [4096]u8 = undefined;
    const body_reader = req.readerExpectContinue(&body_framing_buf) catch |err| {
        log.err("failed to prepare request body reader: {t}", .{err});
        try req.respond("400 Bad Request", .{ .status = .bad_request });
        return null;
    };

    const raw_body = body_reader.allocRemaining(arena, .limited(MAX_CODEGEN_BODY_SIZE)) catch |err| switch (err) {
        error.StreamTooLong => {
            try req.respond("413 Payload Too Large", .{ .status = .payload_too_large });
            return null;
        },
        else => return err,
    };

    return std.json.parseFromSliceLeaky(std.json.Value, arena, raw_body, .{}) catch |err| {
        log.err("invalid JSON in {s} body: {t}", .{ req.head.target, err });
        try req.respond("400 Bad Request: invalid JSON", .{ .status = .bad_request });
        return null;
    };
}

fn stringField(v: std.json.Value, name: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const f = v.object.get(name) orelse return null;
    return if (f == .string) f.string else null;
}

fn respondText(req: *std.http.Server.Request, status: std.http.Status, text: []const u8) !void {
    try req.respond(text, .{
        .status = status,
        .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
    });
}

/// POST /api/save - saves the editor's drawing as a page like the old
/// generator did. The body is
///
///     {"path": <the opened file, or null>, "svg": <the drawing's SVG>,
///      "json": <the drawing data as text>}
///
/// The page goes to the drawing the project settings name for `path`
/// (e.g. main.c -> doc/main.html), or to `path` itself if it is a .html
/// file. Without a path a "Save As" dialog asks where; 204 if canceled.
/// Responds {"path", "fname", "drawing_path"} like /api/pick-file, where
/// "path" is the file the GUI should keep using.
fn handleSave(io: Io, gpa: std.mem.Allocator, req: *std.http.Server.Request, public_dir: ?[]const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (req.head.method != .POST) {
        try req.respond("405 Method Not Allowed", .{
            .status = .method_not_allowed,
            .extra_headers = &.{.{ .name = "allow", .value = "POST" }},
        });
        return;
    }

    const body = try readJsonBody(arena, req) orelse return;
    const svg = stringField(body, "svg");
    const json_text = stringField(body, "json");
    if (svg == null or json_text == null) {
        try req.respond("400 Bad Request: expected {\"path\": ..., \"svg\": ..., \"json\": ...}", .{ .status = .bad_request });
        return;
    }
    const opened: ?[]const u8 = if (stringField(body, "path")) |p| (if (p.len > 0) p else null) else null;

    var msg: []const u8 = "";
    const html_path = if (opened) |p|
        project.drawingPathFor(io, arena, p, &msg) catch |err| switch (err) {
            error.ProjectError => {
                log.err("{s}", .{msg});
                return respondText(req, .unprocessable_entity, msg);
            },
            else => return err,
        }
    else
        try ui.saveFileNative(io, arena) orelse {
            try req.respond("", .{ .status = .no_content });
            return;
        };

    const css = try drawingCss(io, arena, public_dir);
    project.saveDrawing(io, arena, html_path, svg.?, json_text.?, css, &msg) catch |err| switch (err) {
        error.ProjectError => {
            log.err("{s}", .{msg});
            return respondText(req, .unprocessable_entity, msg);
        },
        else => return err,
    };
    log.info("saved drawing {s}", .{html_path});

    const path = opened orelse html_path;
    const response = try std.json.Stringify.valueAlloc(arena, .{
        .path = path,
        .fname = std.fs.path.basename(path),
        .drawing_path = html_path,
    }, .{});
    try req.respond(response, .{
        .status = .ok,
        .extra_headers = &.{.{ .name = "content-type", .value = "application/json; charset=utf-8" }},
    });
}

/// The editor's drawing.css, which the saved page embeds.
fn drawingCss(io: Io, arena: std.mem.Allocator, public_dir: ?[]const u8) ![]const u8 {
    const dir = public_dir orelse return embeddedFile("drawing.css") orelse "";
    var root = try Io.Dir.cwd().openDir(io, dir, .{});
    defer root.close(io);
    return root.readFileAlloc(io, "drawing.css", arena, .unlimited) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
}

/// The outcome of a code generation request, sent to the GUI as JSON.
const CodegenReport = struct {
    ok: bool,
    /// Why no job could run (e.g. invalid settings), else null.
    @"error": ?[]const u8 = null,
    /// The object of the drawing that `error` is about, e.g. the state with
    /// a syntax error in its text, so the GUI can point at it.
    location: ?project.ErrorLocation = null,
    jobs: []const Job = &.{},

    const Job = struct {
        title: []const u8,
        ok: bool,
        output: []const u8,
        @"error": ?[]const u8,
    };

    /// The same as text for the server log, one line per job.
    fn text(self: CodegenReport, arena: std.mem.Allocator) ![]const u8 {
        if (self.@"error") |e| return e;
        var out: std.ArrayList(u8) = .empty;
        for (self.jobs) |j| {
            if (j.@"error") |e| {
                try out.print(arena, "FAILED {s}: {s}\n", .{ j.title, e });
            } else {
                try out.print(arena, "OK     {s}: {s}\n", .{ j.title, j.output });
            }
        }
        return out.items;
    }
};

/// Run the jobs of the project of `path` with the drawing sent by the GUI.
fn runCodegen(io: std.Io, arena: std.mem.Allocator, path: []const u8, drawing: std.json.Value) !CodegenReport {
    var msg: []const u8 = "";
    const prj = project.Project.load(io, arena, path, &msg) catch |err| switch (err) {
        error.ProjectError => return .{ .ok = false, .@"error" = msg },
        else => return err,
    };
    var location: ?project.ErrorLocation = null;
    const results = prj.generateFrom(io, arena, drawing, &msg, &location) catch |err| switch (err) {
        error.ProjectError => return .{ .ok = false, .@"error" = msg, .location = location },
        else => return err,
    };

    const jobs = try arena.alloc(CodegenReport.Job, results.len);
    var ok = true;
    for (results, jobs) |r, *j| {
        if (r.err != null) ok = false;
        j.* = .{ .title = r.title, .ok = r.err == null, .output = r.output_path, .@"error" = r.err };
    }
    return .{ .ok = ok, .jobs = jobs };
}

/// Serve the editor's files: the embedded ones, or the files of
/// `public_dir` if given (for frontend development without rebuilding).
fn serveFile(io: Io, gpa: std.mem.Allocator, req: *std.http.Server.Request, public_dir: ?[]const u8) !void {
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

    const dir = public_dir orelse {
        const contents = embeddedFile(rel_path) orelse {
            try req.respond("404 Not Found", .{ .status = .not_found });
            return;
        };
        try req.respond(contents, .{
            .status = .ok,
            .extra_headers = &.{.{ .name = "content-type", .value = contentTypeFor(rel_path) }},
        });
        return;
    };

    var root = try Io.Dir.cwd().openDir(io, dir, .{});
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

    const picked_path = ui.pickFileNative(io, arena) catch |err| {
        log.err("failed to launch file dialog: {t}", .{err});
        try req.respond("Failed to open file dialog", .{ .status = .internal_server_error });
        return;
    };

    const path = picked_path orelse {
        // User closed/canceled the dialog - nothing to send back.
        try req.respond("", .{ .status = .no_content });
        return;
    };

    var msg: []const u8 = "";
    const contents = project.openDrawing(io, arena, path, &msg) catch |err| switch (err) {
        error.ProjectError => {
            log.err("cannot open {s}: {s}", .{ path, msg });
            try req.respond(msg, .{
                .status = .unprocessable_entity,
                .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
            });
            return;
        },
        else => return err,
    };

    const basename = std.fs.path.basename(path);
    const encoded_name = try percentEncode(arena, basename);

    try req.respond(contents, .{
        .status = .ok,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json; charset=utf-8" },
            // Browsers/headers must be ASCII, so the filename travels
            // percent-encoded; decode it on the JS side.
            .{ .name = "x-file-name", .value = encoded_name },
        },
    });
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

/// An embedded file of public/. Like a directory on disk, a path without a
/// file of its own serves its index.html.
fn embeddedFile(rel_path: []const u8) ?[]const u8 {
    const path = std.mem.trimEnd(u8, rel_path, "/");
    for (public_files.files) |f| {
        if (std.mem.eql(u8, f.path, path)) return f.data;
    }
    for (public_files.files) |f| {
        if (path.len == 0) {
            if (std.mem.eql(u8, f.path, "index.html")) return f.data;
        } else if (std.mem.startsWith(u8, f.path, path) and std.mem.eql(u8, f.path[path.len..], "/index.html")) {
            return f.data;
        }
    }
    return null;
}

test "embeddedFile" {
    try std.testing.expect(embeddedFile("index.html") != null);
    try std.testing.expectEqual(embeddedFile("index.html"), embeddedFile(""));
    try std.testing.expect(embeddedFile("modules/gui.mjs") != null);
    try std.testing.expect(embeddedFile("missing.js") == null);
    try std.testing.expect(embeddedFile("modules") == null);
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
/// so requests can't escape the served directory.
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
