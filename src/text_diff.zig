//! Readable difference of two texts for the golden test runners.

const std = @import("std");
const Allocator = std.mem.Allocator;

const context_lines = 3;
const max_hunk_lines = 15;

fn splitLines(gpa: Allocator, s: []const u8) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |line| try lines.append(gpa, line);
    return lines.items;
}

/// Print the differing region between the common prefix and suffix, which
/// is enough to locate a template problem.
pub fn printDiff(name: []const u8, expected: []const u8, actual: []const u8) void {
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
