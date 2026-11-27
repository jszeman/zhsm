//! Golden IR check: run the Zig IR pipeline on a drawing and compare the
//! result with the IR produced by the old Python code generator.
//!
//! Usage: golden <name.drawing.json> <name.ir.json> [max_lines]
//!
//! Exits with 1 if the IRs differ. Each case runs as its own process (one
//! build step per case, see build.zig), so a panic in one drawing doesn't
//! hide the results of the others.

const std = @import("std");
const codegen = @import("codegen.zig");
const irdiff = @import("irdiff.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) {
        std.debug.print("usage: {s} <drawing.json> <ir.json> [max_lines]\n", .{args[0]});
        std.process.exit(2);
    }
    const max_lines = if (args.len > 3) try std.fmt.parseInt(usize, args[3], 10) else 30;

    const cwd = std.Io.Dir.cwd();
    const drawing_src = try cwd.readFileAlloc(io, args[1], arena, .unlimited);
    const expected_src = try cwd.readFileAlloc(io, args[2], arena, .unlimited);

    const drawing = try std.json.parseFromSliceLeaky(std.json.Value, arena, drawing_src, .{});
    const expected = try std.json.parseFromSliceLeaky(std.json.Value, arena, expected_src, .{});

    const name = std.fs.path.basename(args[2]);

    var ir = try codegen.IR.init(arena);
    ir.process(arena, drawing) catch |err| {
        std.debug.print("{s}: IR.process failed: {t}\n{s}\n", .{ name, err, ir.error_msg });
        std.process.exit(1);
    };

    const report = try irdiff.diff(arena, expected, ir.data);
    if (report.count() == 0) return;

    std.debug.print("{s}: {d} difference(s)\n", .{ name, report.count() });
    for (report.lines.items[0..@min(max_lines, report.count())]) |line| {
        std.debug.print("  {s}\n", .{line});
    }
    if (report.count() > max_lines) {
        std.debug.print("  ... {d} more\n", .{report.count() - max_lines});
    }
    std.process.exit(1);
}
