//! Golden render check: process a drawing, render a template with the Zig
//! IR and compare the output with the output of the old Python generator
//! (fixtures from tools/gen_golden.py).
//!
//! Usage: render_golden <test_data_dir> <job.json> <expected.out> [actual_out_path]
//!
//! Exits with 1 if the outputs differ. If `actual_out_path` is given, the
//! rendered text is written there for inspection.

const std = @import("std");
const codegen = @import("codegen.zig");
const render = @import("render.zig");
const templates = @import("templates.zig");
const text_diff = @import("text_diff.zig");

const Value = std.json.Value;
const Allocator = std.mem.Allocator;


pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.arena.allocator();

    const args = try init.minimal.args.toSlice(gpa);
    if (args.len < 4) {
        std.debug.print("usage: {s} <test_data_dir> <job.json> <expected.out> [actual_out_path]\n", .{args[0]});
        std.process.exit(2);
    }
    const cwd = std.Io.Dir.cwd();
    var test_data = try cwd.openDir(io, args[1], .{});
    defer test_data.close(io);

    const job_name = std.fs.path.stem(std.fs.path.stem(args[2]));
    const job = try std.json.parseFromSliceLeaky(Value, gpa, try cwd.readFileAlloc(io, args[2], gpa, .unlimited), .{});
    const expected = try cwd.readFileAlloc(io, args[3], gpa, .unlimited);

    const drawing_path = job.object.get("drawing").?.string;
    const drawing = try std.json.parseFromSliceLeaky(Value, gpa, try test_data.readFileAlloc(io, drawing_path, gpa, .unlimited), .{});

    var ir = try codegen.IR.init(gpa);
    ir.process(gpa, drawing) catch |err| {
        std.debug.print("{s}: IR.process failed: {t}\n{s}\n", .{ job_name, err, ir.error_msg });
        std.process.exit(1);
    };
    try ir.data.object.put(gpa, "template_params", job.object.get("template_params").?);
    if (job.object.get("raw_data").?.bool) {
        try ir.data.object.put(gpa, "raw_data", drawing.object.get("data").?);
    }

    const template_name = job.object.get("template").?.string;
    const source = try findTemplate(io, gpa, test_data, job.object.get("search_path").?, template_name);

    const actual = render.render(gpa, source, template_name, ir.data, null) catch |err| {
        std.debug.print("{s}: render failed: {t}\n", .{ job_name, err });
        std.process.exit(1);
    };

    if (args.len > 4) {
        try cwd.writeFile(io, .{ .sub_path = args[4], .data = actual });
    }

    if (std.mem.eql(u8, expected, actual)) return;

    text_diff.printDiff(job_name, expected, actual);
    std.process.exit(1);
}

/// First template with this name along the search path, like Jinja's
/// FileSystemLoader. "@builtin" stands for the embedded templates.
fn findTemplate(io: std.Io, gpa: Allocator, root: std.Io.Dir, search_path: Value, name: []const u8) ![]const u8 {
    for (search_path.array.items) |dir| {
        if (std.mem.eql(u8, dir.string, "@builtin")) {
            if (templates.get(name)) |source| return source;
            continue;
        }
        const path = try std.fs.path.join(gpa, &.{ dir.string, name });
        return root.readFileAlloc(io, path, gpa, .unlimited) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
    }
    return error.TemplateNotFound;
}
