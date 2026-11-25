//! Compare a generated IR against a reference IR (produced by the old Python
//! code generator, see tools/gen_golden.py).
//!
//! The comparison is a "subset" check: every field present in the reference
//! must exist in the generated IR with an equal value. The Zig IR may carry
//! extra fields (guard_neg, extend_super, ...), except inside keyed
//! collections (states, signals, guards, notes) where an extra key means an
//! extra state or handler would be generated, so it is reported.

const std = @import("std");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

/// Reference fields that are not part of the template contract and are
/// therefore not compared.
const ignored_keys = [_][]const u8{
    // Raw drawing hierarchy, not used by any template.
    "children",
};

/// Objects whose keys are identifiers (state ids, signal names, guard keys)
/// rather than fixed field names. Extra keys in these are reported.
const keyed_collections = [_][]const u8{ "states", "signals", "guards", "notes" };

/// Top-level lists that are sets in the Python IR. Compared order-insensitive.
const set_lists = [_][]const u8{ "user_funcs", "user_guards", "user_signals", "user_inc_funcs", "user_inc_guards" };

/// Intentional deviations from the Python IR.
///
/// `target` (guards, sys_signals.init): Python keeps the target drawn in the
/// diagram, which may be a composite state, and only resolves `target_title`
/// to the leaf state actually entered. The Zig IR points `target` at that
/// leaf too. Templates never used `target`, so only whether a transition
/// exists (empty vs. non-empty) is compared.
fn deviationEqual(key: []const u8, expected: Value, actual: Value) bool {
    if (std.mem.eql(u8, key, "target") and expected == .string and actual == .string) {
        return (expected.string.len == 0) == (actual.string.len == 0);
    }
    return false;
}

const max_value_len = 160;

pub const Report = struct {
    gpa: Allocator,
    lines: std.ArrayList([]const u8) = .empty,

    pub fn count(self: Report) usize {
        return self.lines.items.len;
    }

    fn add(self: *Report, comptime fmt: []const u8, args: anytype) !void {
        try self.lines.append(self.gpa, try std.fmt.allocPrint(self.gpa, fmt, args));
    }
};

fn contains(list: []const []const u8, s: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, s)) return true;
    }
    return false;
}

/// Compact JSON rendering of a value, truncated for readability.
fn show(gpa: Allocator, v: ?Value) ![]const u8 {
    const value = v orelse return "<missing>";
    const s = try std.json.Stringify.valueAlloc(gpa, value, .{});
    if (s.len <= max_value_len) return s;
    return std.fmt.allocPrint(gpa, "{s}...", .{s[0..max_value_len]});
}

fn childPath(gpa: Allocator, path: []const u8, key: []const u8) ![]const u8 {
    const plain = for (key) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) break false;
    } else key.len > 0;

    if (path.len == 0) return gpa.dupe(u8, key);
    if (plain) return std.fmt.allocPrint(gpa, "{s}.{s}", .{ path, key });
    return std.fmt.allocPrint(gpa, "{s}[\"{s}\"]", .{ path, key });
}

fn scalarEqual(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |x| x == b.bool,
        .integer => |x| x == b.integer,
        .float => |x| x == b.float,
        .number_string => |x| std.mem.eql(u8, x, b.number_string),
        .string => |x| std.mem.eql(u8, x, b.string),
        .array, .object => unreachable,
    };
}

fn lessThanString(_: void, a: Value, b: Value) bool {
    const as = if (a == .string) a.string else "";
    const bs = if (b == .string) b.string else "";
    return std.mem.lessThan(u8, as, bs);
}

fn sortedCopy(gpa: Allocator, v: Value) !Value {
    if (v != .array) return v;
    var copy: std.json.Array = .init(gpa);
    try copy.appendSlice(v.array.items);
    std.mem.sort(Value, copy.items, {}, lessThanString);
    return .{ .array = copy };
}

fn diffValue(report: *Report, path: []const u8, key: []const u8, expected: Value, actual: Value) anyerror!void {
    const gpa = report.gpa;

    switch (expected) {
        .object => |exp_obj| {
            if (actual != .object) {
                return report.add("{s}: expected object, got {s}", .{ path, try show(gpa, actual) });
            }
            const act_obj = actual.object;

            var it = exp_obj.iterator();
            while (it.next()) |entry| {
                const k = entry.key_ptr.*;
                if (contains(&ignored_keys, k)) continue;
                const sub = try childPath(gpa, path, k);
                const act_v = act_obj.get(k) orelse {
                    try report.add("{s}: missing (expected {s})", .{ sub, try show(gpa, entry.value_ptr.*) });
                    continue;
                };
                try diffValue(report, sub, k, entry.value_ptr.*, act_v);
            }

            if (contains(&keyed_collections, key)) {
                var act_it = act_obj.iterator();
                while (act_it.next()) |entry| {
                    if (exp_obj.contains(entry.key_ptr.*)) continue;
                    const sub = try childPath(gpa, path, entry.key_ptr.*);
                    try report.add("{s}: unexpected entry {s}", .{ sub, try show(gpa, entry.value_ptr.*) });
                }
            }
        },
        .array => |exp_arr| {
            if (actual != .array) {
                return report.add("{s}: expected {s}, got {s}", .{ path, try show(gpa, expected), try show(gpa, actual) });
            }

            var exp_items = exp_arr.items;
            var act_items = actual.array.items;
            if (contains(&set_lists, key)) {
                exp_items = (try sortedCopy(gpa, expected)).array.items;
                act_items = (try sortedCopy(gpa, actual)).array.items;
            }

            if (exp_items.len != act_items.len) {
                return report.add("{s}: expected {s}, got {s}", .{ path, try show(gpa, expected), try show(gpa, actual) });
            }

            // Report a mismatching list as one line, it is easier to read than
            // per-element differences (e.g. a function missing from a path).
            var tmp: Report = .{ .gpa = gpa };
            for (exp_items, act_items, 0..) |e, a, i| {
                const sub = try std.fmt.allocPrint(gpa, "{s}[{d}]", .{ path, i });
                try diffValue(&tmp, sub, "", e, a);
            }
            if (tmp.count() > 0) {
                try report.add("{s}: expected {s}, got {s}", .{ path, try show(gpa, expected), try show(gpa, actual) });
            }
        },
        else => {
            if (deviationEqual(key, expected, actual)) return;
            if (actual == .object or actual == .array or !scalarEqual(expected, actual)) {
                try report.add("{s}: expected {s}, got {s}", .{ path, try show(gpa, expected), try show(gpa, actual) });
            }
        },
    }
}

/// Compare `actual` against the reference `expected`. All allocations go to
/// `gpa`, use an arena.
pub fn diff(gpa: Allocator, expected: Value, actual: Value) !Report {
    var report: Report = .{ .gpa = gpa };
    try diffValue(&report, "", "", expected, actual);
    return report;
}

fn parse(gpa: Allocator, s: []const u8) !Value {
    return (try std.json.parseFromSliceLeaky(Value, gpa, s, .{}));
}

test "irdiff: subset match ignores extra fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    const r = try diff(gpa, try parse(gpa,
        \\{"states": {"s": {"title": "A", "sys_signals": {"init": {}}, "children": ["x"]}},
        \\ "user_funcs": ["b", "a"]}
    ), try parse(gpa,
        \\{"states": {"s": {"title": "A", "extra": 1, "sys_signals": {"init": {"funcs": []}}, "children": []}},
        \\ "user_funcs": ["a", "b"]}
    ));
    try std.testing.expectEqual(0, r.count());
}

test "irdiff: target only needs to agree on transition presence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    const same = try diff(gpa, try parse(gpa,
        \\{"g": {"target": "state_1"}}
    ), try parse(gpa,
        \\{"g": {"target": "state_2"}}
    ));
    try std.testing.expectEqual(0, same.count());

    const lost = try diff(gpa, try parse(gpa,
        \\{"g": {"target": "state_1"}, "h": {"target": ""}}
    ), try parse(gpa,
        \\{"g": {"target": ""}, "h": {"target": "state_2"}}
    ));
    try std.testing.expectEqual(2, lost.count());
}

test "irdiff: reports mismatches, missing and extra keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    const r = try diff(gpa, try parse(gpa,
        \\{"states": {"s": {"title": "A", "num": 0, "funcs": [["f", ""]]}}}
    ), try parse(gpa,
        \\{"states": {"s": {"title": "B", "funcs": [["g", ""]]}, "t": {}}}
    ));
    try std.testing.expectEqual(4, r.count());
    try std.testing.expectEqualStrings("states.s.title: expected \"A\", got \"B\"", r.lines.items[0]);
    try std.testing.expectEqualStrings("states.s.num: missing (expected 0)", r.lines.items[1]);
    try std.testing.expectEqualStrings("states.t: unexpected entry {}", r.lines.items[3]);
}
