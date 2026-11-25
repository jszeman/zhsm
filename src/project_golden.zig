//! End-to-end project check: copy a project fixture into a work directory,
//! run the code generation jobs of its entry files and compare the result
//! with the files the old Python generator produced.
//!
//! Usage: project_golden <fixture_dir> <work_dir>
//!
//! The fixture directory contains:
//!   input/     the project before code generation
//!   expected/  the files the jobs must produce (compared byte for byte)
//!   case.json  {"entries": ["path/of/entry.h", ...]}, relative to input/
//!
//! Exits with 1 on any difference or job error.

const std = @import("std");
const project = @import("project.zig");
const text_diff = @import("text_diff.zig");

const Io = std.Io;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.arena.allocator();

    const args = try init.minimal.args.toSlice(gpa);
    if (args.len < 3) {
        std.debug.print("usage: {s} <fixture_dir> <work_dir>\n", .{args[0]});
        std.process.exit(2);
    }
    const cwd = Io.Dir.cwd();
    var fixture = try cwd.openDir(io, args[1], .{});
    defer fixture.close(io);
    const name = std.fs.path.basename(args[1]);

    // Start from an empty work directory.
    try cwd.deleteTree(io, args[2]);
    try cwd.createDirPath(io, args[2]);
    var work = try cwd.openDir(io, args[2], .{});
    defer work.close(io);
    const work_path = try cwd.realPathFileAlloc(io, args[2], gpa);

    try copyTree(io, gpa, fixture, "input", work);

    const case = try std.json.parseFromSliceLeaky(Value, gpa, try fixture.readFileAlloc(io, "case.json", gpa, .unlimited), .{});
    var failed = false;

    for (case.object.get("entries").?.array.items) |entry| {
        const entry_path = try std.fs.path.join(gpa, &.{ work_path, entry.string });
        var msg: []const u8 = "";
        const prj = project.Project.load(io, gpa, entry_path, &msg) catch |err| {
            std.debug.print("{s}: loading {s} failed: {t} {s}\n", .{ name, entry.string, err, msg });
            std.process.exit(1);
        };
        const results = prj.generate(io, gpa, &msg) catch |err| {
            std.debug.print("{s}: generating {s} failed: {t} {s}\n", .{ name, entry.string, err, msg });
            std.process.exit(1);
        };
        for (results) |r| if (r.err) |e| {
            std.debug.print("{s}: job \"{s}\" of {s} failed: {s}\n", .{ name, r.title, entry.string, e });
            failed = true;
        };
    }

    var expected_dir = try fixture.openDir(io, "expected", .{ .iterate = true });
    defer expected_dir.close(io);
    var walker = try expected_dir.walk(gpa);
    while (try walker.next(io)) |e| {
        if (e.kind != .file) continue;
        const rel = try gpa.dupe(u8, e.path);
        const expected = try expected_dir.readFileAlloc(io, rel, gpa, .unlimited);
        const actual = work.readFileAlloc(io, rel, gpa, .unlimited) catch |err| {
            std.debug.print("{s}: {s} was not generated: {t}\n", .{ name, rel, err });
            failed = true;
            continue;
        };
        if (!std.mem.eql(u8, expected, actual)) {
            text_diff.printDiff(try std.fmt.allocPrint(gpa, "{s}: {s}", .{ name, rel }), expected, actual);
            if (std.mem.indexOf(u8, expected, "\r\n") != null and std.mem.indexOf(u8, actual, "\r\n") == null) {
                std.debug.print("  (expected CRLF line endings)\n", .{});
            }
            failed = true;
        }
    }

    if (failed) std.process.exit(1);
}

/// Copy the directory `sub_path` of `src` with all its content into `dst`.
fn copyTree(io: Io, gpa: Allocator, src: Io.Dir, sub_path: []const u8, dst: Io.Dir) !void {
    var dir = try src.openDir(io, sub_path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(gpa);
    while (try walker.next(io)) |e| {
        switch (e.kind) {
            .directory => try dst.createDirPath(io, e.path),
            .file => {
                const data = try dir.readFileAlloc(io, e.path, gpa, .unlimited);
                if (std.fs.path.dirname(e.path)) |parent| try dst.createDirPath(io, parent);
                try dst.writeFile(io, .{ .sub_path = e.path, .data = data });
            },
            else => {},
        }
    }
}
