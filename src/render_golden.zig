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

const Value = std.json.Value;
const Allocator = std.mem.Allocator;

const context_lines = 3;
const max_hunk_lines = 15;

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
        std.debug.print("{s}: IR.process failed: {t}\n", .{ job_name, err });
        std.process.exit(1);
    };
    try ir.data.object.put(gpa, "template_params", job.object.get("template_params").?);
    if (job.object.get("raw_data").?.bool) {
        try ir.data.object.put(gpa, "raw_data", drawing.object.get("data").?);
    }

    const template_name = job.object.get("template").?.string;
    const source = try findTemplate(io, gpa, test_data, job.object.get("search_path").?, template_name);

    const actual = render.render(gpa, source, template_name, ir.data) catch |err| {
        std.debug.print("{s}: render failed: {t}\n", .{ job_name, err });
        std.process.exit(1);
    };

    if (args.len > 4) {
        try cwd.writeFile(io, .{ .sub_path = args[4], .data = actual });
    }

    if (std.mem.eql(u8, expected, actual)) return;

    printDiff(job_name, expected, actual);
    std.process.exit(1);
}

/// First template with this name along the search path, like Jinja's
/// FileSystemLoader.
fn findTemplate(io: std.Io, gpa: Allocator, root: std.Io.Dir, search_path: Value, name: []const u8) ![]const u8 {
    for (search_path.array.items) |dir| {
        const path = try std.fs.path.join(gpa, &.{ dir.string, name });
        return root.readFileAlloc(io, path, gpa, .unlimited) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
    }
    return error.TemplateNotFound;
}

fn splitLines(gpa: Allocator, s: []const u8) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |line| try lines.append(gpa, line);
    return lines.items;
}

/// Print the differing region between the common prefix and suffix, which
/// is enough to locate a template problem.
fn printDiff(name: []const u8, expected: []const u8, actual: []const u8) void {
    var buf: [1 << 16]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const exp = splitLines(fba.allocator(), expected) catch return;
    const act = splitLines(fba.allocator(), actual) catch return;

    var start: usize = 0;
    while (start < exp.len and start < act.len and std.mem.eql(u8, exp[start], act[start])) start += 1;

    var exp_end = exp.len;
    var act_end = act.len;
    while (exp_end > start and act_end > start and std.mem.eql(u8, exp[exp_end - 1], act[act_end - 1])) {
        exp_end -= 1;
        act_end -= 1;
    }

    std.debug.print("{s}: output differs ({d} vs {d} lines), first difference at line {d}\n", .{ name, exp.len, act.len, start + 1 });
    const ctx_start = start -| context_lines;
    for (exp[ctx_start..start]) |line| std.debug.print("   {s}\n", .{visible(line)});
    for (exp[start..@min(exp_end, start + max_hunk_lines)]) |line| std.debug.print("  -{s}\n", .{visible(line)});
    if (exp_end - start > max_hunk_lines) std.debug.print("  -... {d} more\n", .{exp_end - start - max_hunk_lines});
    for (act[start..@min(act_end, start + max_hunk_lines)]) |line| std.debug.print("  +{s}\n", .{visible(line)});
    if (act_end - start > max_hunk_lines) std.debug.print("  +... {d} more\n", .{act_end - start - max_hunk_lines});
}

/// Make trailing whitespace visible, it is a common template difference.
fn visible(line: []const u8) []const u8 {
    const S = struct {
        var buf: [512]u8 = undefined;
    };
    const trimmed = std.mem.trimEnd(u8, line, " \t\r");
    if (trimmed.len == line.len or line.len + 1 > S.buf.len) return line;
    @memcpy(S.buf[0..trimmed.len], trimmed);
    var n = trimmed.len;
    for (line[trimmed.len..]) |c| {
        S.buf[n] = switch (c) {
            ' ' => '~',
            '\t' => '>',
            else => '$',
        };
        n += 1;
    }
    return S.buf[0..n];
}
