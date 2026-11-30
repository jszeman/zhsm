//! Command line interface.

const std = @import("std");
const project = @import("project.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const usage =
    \\Usage:
    \\  zhsm [serve] [--host HOST] [--port PORT] [--public DIR] [-s | --server-only]
    \\      Serve the state machine editor (default: 127.0.0.1:27182) and open
    \\      it in a browser window (Chrome or Edge app mode). If zhsm already
    \\      serves on the port, only open another window there. --server-only
    \\      opens no window. The editor is built in; --public serves it from
    \\      DIR instead.
    \\  zhsm gen [--dump-ir] FILE...
    \\      Run the code generation jobs of each FILE (.h, .c or .html) as
    \\      defined in .chsm/<name>.json or .chsm/settings.json.
    \\  zhsm -c [-d] FILE...
    \\      Same as gen, compatible with chsm_backend.py (-d: dump the IR).
    \\  zhsm -h | --help
    \\
;

pub const Serve = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 27182,
    /// Serve the editor from this directory instead of the embedded files.
    public_dir: ?[]const u8 = null,
    /// Open the editor in a browser window (not with --server-only).
    open_browser: bool = true,
};

pub const Gen = struct {
    files: []const []const u8,
    /// Write the IR next to the drawing for every job, like -d of the old
    /// generator.
    dump_ir: bool = false,
};

pub const Command = union(enum) {
    serve: Serve,
    gen: Gen,
    help,
};

/// Parse the arguments after the program name. On error.Usage `msg`
/// describes the problem.
pub fn parse(gpa: Allocator, args: []const []const u8, msg: *[]const u8) !Command {
    if (args.len == 0) return .{ .serve = .{} };

    const first = args[0];
    if (eql(first, "-h") or eql(first, "--help") or eql(first, "help")) return .help;

    // "serve" may be left out before its options.
    const serve_options = [_][]const u8{ "--host", "--port", "--public", "-s", "--server-only" };
    const serve_command = eql(first, "serve");
    const serve_option = for (serve_options) |o| {
        if (eql(first, o)) break true;
    } else false;
    if (serve_command or serve_option) {
        var serve: Serve = .{};
        var i: usize = @intFromBool(serve_command);
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (eql(arg, "-s") or eql(arg, "--server-only")) {
                serve.open_browser = false;
            } else if (eql(arg, "--host")) {
                serve.host = try value(args, &i, msg);
            } else if (eql(arg, "--public")) {
                serve.public_dir = try value(args, &i, msg);
            } else if (eql(arg, "--port")) {
                const text = try value(args, &i, msg);
                serve.port = std.fmt.parseInt(u16, text, 10) catch
                    return usageError(gpa, msg, "invalid port: {s}", .{text});
            } else {
                return usageError(gpa, msg, "unknown serve option: {s}", .{arg});
            }
        }
        return .{ .serve = serve };
    }

    // "gen", or the old generator's "-c" / "-d" flags in any order.
    const legacy = !eql(first, "gen");
    var gen: Gen = .{ .files = &.{} };
    var files: std.ArrayList([]const u8) = .empty;
    var code_gen = !legacy;
    for (args[@intFromBool(!legacy)..]) |arg| {
        if (eql(arg, "--dump-ir") or eql(arg, "-d") or eql(arg, "--dump_ir")) {
            gen.dump_ir = true;
        } else if (legacy and (eql(arg, "-c") or eql(arg, "--code-gen"))) {
            code_gen = true;
        } else if (arg.len > 1 and arg[0] == '-') {
            return usageError(gpa, msg, "unknown option: {s}", .{arg});
        } else {
            try files.append(gpa, arg);
        }
    }
    if (!code_gen) return usageError(gpa, msg, "unknown command: {s}", .{first});
    if (files.items.len == 0) return usageError(gpa, msg, "no FILE given", .{});
    gen.files = files.items;
    return .{ .gen = gen };
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn value(args: []const []const u8, i: *usize, msg: *[]const u8) ![]const u8 {
    if (i.* + 1 >= args.len) {
        msg.* = "missing value";
        return error.Usage;
    }
    i.* += 1;
    return args[i.*];
}

fn usageError(gpa: Allocator, msg: *[]const u8, comptime fmt: []const u8, args: anytype) error{ Usage, OutOfMemory } {
    msg.* = try std.fmt.allocPrint(gpa, fmt, args);
    return error.Usage;
}

/// Run the jobs of every file and print one line per job to `out`.
/// Returns false if a project could not be loaded or a job failed.
pub fn runGen(io: Io, gpa: Allocator, gen: Gen, out: *Io.Writer) !bool {
    var ok = true;
    for (gen.files) |file| {
        var msg: []const u8 = "";
        var prj = project.Project.load(io, gpa, file, &msg) catch |err| switch (err) {
            error.ProjectError => {
                try out.print("ERROR  {s}: {s}\n", .{ file, msg });
                ok = false;
                continue;
            },
            else => return err,
        };
        prj.dump_ir = gen.dump_ir;

        const results = prj.generate(io, gpa, &msg) catch |err| switch (err) {
            error.ProjectError => {
                try out.print("ERROR  {s}: {s}\n", .{ file, msg });
                ok = false;
                continue;
            },
            else => return err,
        };
        for (results) |r| {
            if (r.err) |e| {
                try out.print("FAILED {s}: {s}\n", .{ r.title, e });
                ok = false;
            } else {
                try out.print("OK     {s}: {s}\n", .{ r.title, r.output_path });
            }
        }
    }
    try out.flush();
    return ok;
}

// -------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn expectParse(expected: Command, args: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var msg: []const u8 = "";
    const cmd = parse(arena.allocator(), args, &msg) catch |err| {
        std.debug.print("{s}\n", .{msg});
        return err;
    };
    try testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(cmd));
    switch (expected) {
        .serve => |s| {
            try testing.expectEqualStrings(s.host, cmd.serve.host);
            try testing.expectEqual(s.port, cmd.serve.port);
            try testing.expectEqualDeep(s.public_dir, cmd.serve.public_dir);
            try testing.expectEqual(s.open_browser, cmd.serve.open_browser);
        },
        .gen => |g| {
            try testing.expectEqual(g.dump_ir, cmd.gen.dump_ir);
            try testing.expectEqual(g.files.len, cmd.gen.files.len);
            for (g.files, cmd.gen.files) |e, a| try testing.expectEqualStrings(e, a);
        },
        .help => {},
    }
}

fn expectUsageError(args: []const []const u8, expected_msg: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var msg: []const u8 = "";
    try testing.expectError(error.Usage, parse(arena.allocator(), args, &msg));
    try testing.expectEqualStrings(expected_msg, msg);
}

test "cli: parse" {
    try expectParse(.{ .serve = .{} }, &.{});
    try expectParse(.{ .serve = .{ .host = "0.0.0.0", .port = 9000 } }, &.{ "serve", "--host", "0.0.0.0", "--port", "9000" });
    try expectParse(.{ .serve = .{ .open_browser = false } }, &.{"-s"});
    try expectParse(.{ .serve = .{ .open_browser = false } }, &.{ "serve", "--server-only" });
    try expectParse(.{ .serve = .{ .port = 8081, .open_browser = false } }, &.{ "--port", "8081", "-s" });
    try expectParse(.{ .serve = .{ .public_dir = "web" } }, &.{ "serve", "--public", "web" });
    try expectParse(.help, &.{"--help"});
    try expectParse(.{ .gen = .{ .files = &.{ "a.h", "b.html" } } }, &.{ "gen", "a.h", "b.html" });
    try expectParse(.{ .gen = .{ .files = &.{"a.h"}, .dump_ir = true } }, &.{ "gen", "--dump-ir", "a.h" });
    // chsm_backend.py compatible forms
    try expectParse(.{ .gen = .{ .files = &.{"a.h"} } }, &.{ "-c", "a.h" });
    try expectParse(.{ .gen = .{ .files = &.{"a.h"}, .dump_ir = true } }, &.{ "-d", "-c", "a.h" });
}

test "cli: usage errors" {
    try expectUsageError(&.{"gen"}, "no FILE given");
    try expectUsageError(&.{ "gen", "-x", "a.h" }, "unknown option: -x");
    try expectUsageError(&.{"a.h"}, "unknown command: a.h");
    try expectUsageError(&.{ "serve", "--port", "http" }, "invalid port: http");
    try expectUsageError(&.{ "serve", "--port" }, "missing value");
}

test "cli: runGen reports missing files" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var out: Io.Writer.Allocating = .init(arena.allocator());

    const ok = try runGen(testing.io, arena.allocator(), .{ .files = &.{"does/not/exist.h"} }, &out.writer);
    try testing.expect(!ok);
    try testing.expectStringStartsWith(out.written(), "ERROR  does/not/exist.h: cannot open does/not/exist.h");
}
