const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const log = std.log.scoped(.server);

const ui = @import("ui.zig");
const project = @import("project.zig");
const cli = @import("cli.zig");
/// The editor's web frontend (public/), embedded by build.zig.
const public_files = @import("public_files");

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
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);

    log.info("Serving {s} on http://{s}:{d}", .{ options.public_dir orelse "the built-in editor", options.host, options.port });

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
        else
            serveFile(io, gpa, &req, public_dir);

        result catch |err| {
            log.err("failed to serve \"{s}\": {t}", .{ req.head.target, err });
            req.respond("500 Internal Server Error", .{ .status = .internal_server_error }) catch return;
        };

        if (!req.head.keep_alive) return;
    }
}

/// POST /api/codegen - accepts a JSON design document in the request body
/// (e.g. `fetch('/api/codegen', { method: 'POST', body: JSON.stringify(design) })`
/// from the frontend), generates source code from it, and returns the
/// generated code as the response body.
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

    // Buffer for the HTTP body-framing machinery (chunked/content-length
    // bookkeeping) - not a size cap on the body itself, that's enforced
    // below via the `.limited(...)` passed to allocRemaining.
    var body_framing_buf: [4096]u8 = undefined;
    const body_reader = req.readerExpectContinue(&body_framing_buf) catch |err| {
        log.err("failed to prepare request body reader: {t}", .{err});
        try req.respond("400 Bad Request", .{ .status = .bad_request });
        return;
    };

    const raw_body = body_reader.allocRemaining(arena, .limited(MAX_CODEGEN_BODY_SIZE)) catch |err| switch (err) {
        error.StreamTooLong => {
            try req.respond("413 Payload Too Large", .{ .status = .payload_too_large });
            return;
        },
        else => return err,
    };

    var parsed = std.json.parseFromSlice(std.json.Value, arena, raw_body, .{}) catch |err| {
        log.err("invalid JSON in /api/codegen body: {t}", .{err});
        try req.respond("400 Bad Request: invalid JSON", .{ .status = .bad_request });
        return;
    };
    defer parsed.deinit();

    const body = parsed.value;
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
    log.info("codegen for {s}:\n{s}", .{ path.?.string, report.text });

    try req.respond(report.text, .{
        .status = if (report.ok) .ok else .unprocessable_entity,
        .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
    });
}

const CodegenReport = struct {
    ok: bool,
    text: []const u8,
};

/// Run the jobs of the project of `path` with the drawing sent by the GUI
/// and describe the outcome, one line per job.
fn runCodegen(io: std.Io, arena: std.mem.Allocator, path: []const u8, drawing: std.json.Value) !CodegenReport {
    var msg: []const u8 = "";
    const prj = project.Project.load(io, arena, path, &msg) catch |err| switch (err) {
        error.ProjectError => return .{ .ok = false, .text = msg },
        else => return err,
    };
    const results = prj.generateFrom(io, arena, drawing, &msg) catch |err| switch (err) {
        error.ProjectError => return .{ .ok = false, .text = msg },
        else => return err,
    };

    var text: std.ArrayList(u8) = .empty;
    var ok = true;
    for (results) |r| {
        if (r.err) |e| {
            ok = false;
            try text.print(arena, "FAILED {s}: {s}\n", .{ r.title, e });
        } else {
            try text.print(arena, "OK     {s}: {s}\n", .{ r.title, r.output_path });
        }
    }
    return .{ .ok = ok, .text = text.items };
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
