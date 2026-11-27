const std = @import("std");
const json = std.json;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const lexer = @import("lexer.zig");
const Token = lexer.Token;
const TokenList = std.ArrayList(Token);

// zig fmt: off
const States = enum {
    start,
    signal,
    sys_signal,
    guard,
    guard_param,
    expect_rsquare,
    handler,
    func,
    func_group,
    func_group_param,
    expect_slash,
};
// zig fmt: on

/// Add function call to a guard. Function calls are stored as
/// [function_name, function_param] pairs. Here params means all
/// parameters given to the function.
fn add_func_to_guard(
    gpa: Allocator,
    guard: *Value,
    func_name: Token,
    func_param: Token,
    lists: *Value,
) !void {
    if (guard.* != .object) return error.NotAnObject;

    const grp = if (func_param.slice.len > 0) "user_inc_funcs" else "user_funcs";
    try add_string_to_group(lists, grp, func_name.slice);

    var func: Value = .{ .array = .init(gpa) };
    try func.array.append(.{ .string = func_name.slice });
    try func.array.append(.{ .string = func_param.slice });

    const funcs = guard.*.object.getPtr("funcs") orelse return error.MissingFuncsArray;

    try funcs.*.array.append(func);
}

/// Add a guard to a signal and return it.
///
/// If the guard already exists, the existing one is returned so new function
/// calls are appended to it. This is how a handler written in the state text
/// ("SIG/ func()") and a transition arrow labeled with the same signal
/// ("SIG") end up in one guard: the arrow only sets the target. Two
/// different targets for the same guard are an error.
fn add_guard_to_signal(
    gpa: Allocator,
    signal: *Value,
    guard_name: Token,
    guard_param: Token,
    guard_neg: bool,
    extend_super: bool,
    target: []const u8,
    target_title: []const u8,
    lca: []const u8,
    lists: *Value,
) !*Value {
    if (signal.* != .object) return error.NotAnObject;

    const guards = signal.*.object.getPtr("guards") orelse return error.MissingGuardsObj;

    const grp = if (guard_param.slice.len > 0) "user_inc_guards" else "user_guards";
    try add_string_to_group(lists, grp, guard_name.slice);

    // "[g()]" and "[not g()]" are different guards: they must neither
    // merge here nor hide each other when parent handlers are flattened.
    const guard_key = if (guard_name.slice.len > 0)
        try std.fmt.allocPrint(gpa, "{s}{s}({s})", .{ if (guard_neg) "not " else "", guard_name.slice, guard_param.slice })
    else
        "";

    if (guards.*.object.getPtr(guard_key)) |existing| {
        // "SIG /+ f()" in the state text and an arrow labeled "SIG" share
        // the guard; whichever is parsed first must not drop the "/+".
        if (extend_super) try existing.object.put(gpa, "extend_super", .{ .bool = true });
        if (target.len > 0) {
            const old_target = existing.object.get("target").?.string;
            if (old_target.len > 0 and !std.mem.eql(u8, old_target, target)) {
                return error.GuardTargetConflict;
            }
            try existing.object.put(gpa, "target", .{ .string = target });
            try existing.object.put(gpa, "target_title", .{ .string = target_title });
            try existing.object.put(gpa, "lca", .{ .string = lca });
        }
        return existing;
    }

    var guard: Value = .{ .object = .{} };

    try guard.object.put(gpa, "guard_func", .{ .string = guard_name.slice });
    try guard.object.put(gpa, "guard_param", .{ .string = guard_param.slice });
    try guard.object.put(gpa, "guard_neg", .{ .bool = guard_neg });
    try guard.object.put(gpa, "extend_super", .{ .bool = extend_super });
    try guard.object.put(gpa, "target", .{ .string = target });
    try guard.object.put(gpa, "target_title", .{ .string = target_title });
    try guard.object.put(gpa, "lca", .{ .string = lca });
    try guard.object.put(gpa, "funcs", .{ .array = .init(gpa) });

    try guards.*.object.put(gpa, guard_key, guard);

    return guards.*.object.getPtr(guard_key).?;
}

/// Return a signal from a state. If it doesn't exist add a new one.
/// There are two types of signals in the state object:
///     - regular signals, names defined by the user
///     - system signals (entry, exit and init)
/// The main difference is that system signals can't have guards
fn add_signal_to_state(
    gpa: Allocator,
    state: *Value,
    signal: Token,
    lists: *Value,
) !*Value {
    if (state.* != .object) return error.NotAnObject;

    if (signal.slice.len == 0) return state;

    var grp_name: []const u8 = "signals";
    if ((signal.format == .ENTRY) or
        (signal.format == .EXIT) or
        (signal.format == .INIT))
    {
        grp_name = "sys_signals";
    } else {
        try add_string_to_group(lists, "user_signals", signal.slice);
    }

    const signals = state.object.getPtr(grp_name) orelse return error.MissingSignalGroup;

    if (signals.*.object.getPtr(signal.slice)) |existing| {
        return existing;
    }

    var sig: Value = .{ .object = .{} };
    try sig.object.put(gpa, "name", .{ .string = signal.slice });
    try sig.object.put(gpa, "guards", .{ .object = .{} });

    try signals.*.object.put(gpa, signal.slice, sig);

    return signals.*.object.getPtr(signal.slice).?;
}

/// Add a string to the specified array inside a Value
/// This is used to collect signal, function and guard names
/// during parsing
fn add_string_to_group(
    obj: *Value,
    grp_name: []const u8,
    str: []const u8,
) !void {
    if (obj.* != .object) return error.NotAnObject;

    if (str.len == 0) return;

    const grp = obj.object.getPtr(grp_name) orelse return error.MissingStringGroup;

    for (grp.*.array.items) |value| {
        if (value != .string) return error.NotAString;

        if (std.mem.eql(u8, str, value.string)) {
            return;
        }
    }

    try grp.array.append(.{ .string = str });
}

test "add_signal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const gpa = arena.allocator();

    var state: Value = .{ .object = .{} };
    try state.object.put(gpa, "signals", .{ .object = .{} });
    try state.object.put(gpa, "sys_signals", .{ .object = .{} });

    var lists = (try std.json.parseFromSlice(std.json.Value, gpa, EMPTY_LISTS, .{})).value;

    const s = try add_signal_to_state(gpa, &state, .{ .format = .ID, .slice = "SIG" }, &lists);

    const n = s.*.object.get("name");

    try std.testing.expectEqualSlices(u8, n.?.string, "SIG");
    try std.testing.expectEqual(1, lists.object.get("user_signals").?.array.items.len);
}

test {
    _ = lexer;
}

pub fn parse(
    gpa: Allocator,
    txt: []const u8,
    error_str: ?*[]const u8,
    object: *Value,
    target: []const u8,
    target_title: []const u8,
    lca: []const u8,
    lists: *Value,
) !void {
    var tokens = try lexer.lexer(gpa, txt, error_str);
    defer tokens.deinit(gpa);

    // Whether the text contained any handler at all. An empty transition
    // label still describes an (unconditional) transition.
    var produced = false;

    var state: States = .start;

    var signal: *Value = undefined;
    var guard: *Value = undefined;
    var guard_name: Token = undefined;
    var guard_param: Token = undefined;
    var guard_neg: bool = false;
    var func_name: Token = undefined;
    var func_param: Token = undefined;
    const empty: Token = .{ .format = .VOID, .slice = "", .col = 0, .row = 0 };

    for (tokens.items) |token| {
        //std.debug.print("{s}\n", .{token.slice});
        sw: switch (state) {
            .start => switch (token.format) {
                .COMMENT => continue,
                .ID => {
                    signal = try add_signal_to_state(gpa, object, token, lists);
                    produced = true;
                    state = .signal;
                },
                .LSQUARE => {
                    signal = try add_signal_to_state(gpa, object, .{ .format = .ID, .slice = "" }, lists);
                    produced = true;
                    state = .guard;
                },
                .SLASH, .SLASH_PLUS => {
                    // "/ func()": no signal and no guard.
                    signal = try add_signal_to_state(gpa, object, .{ .format = .ID, .slice = "" }, lists);
                    guard = try add_guard_to_signal(gpa, signal, empty, empty, false, token.format == .SLASH_PLUS, target, target_title, lca, lists);
                    produced = true;
                    state = .handler;
                },
                .ENTRY, .EXIT, .INIT => {
                    signal = try add_signal_to_state(gpa, object, token, lists);
                    produced = true;
                    state = .sys_signal;
                },
                .VOID => {},
                .EOL => {},
                else => {
                    if (error_str != null) {
                        error_str.?.* = try lexer.error_desc(gpa, txt, "Unexpected token", token.row, token.col);
                    }
                    return error.UnexpectedToken;
                },
            },
            .signal => switch (token.format) {
                .COMMENT => continue,

                .LSQUARE => {
                    state = .guard;
                },
                .SLASH => {
                    guard = try add_guard_to_signal(gpa, signal, empty, empty, false, false, target, target_title, lca, lists);
                    guard_neg = false;
                    state = .handler;
                },
                .SLASH_PLUS => {
                    guard = try add_guard_to_signal(gpa, signal, empty, empty, false, true, target, target_title, lca, lists);
                    guard_neg = false;
                    state = .handler;
                },
                .EOL, .VOID => {
                    guard = try add_guard_to_signal(gpa, signal, empty, empty, false, false, target, target_title, lca, lists);
                    guard_neg = false;
                    state = .start;
                },
                else => {
                    if (error_str != null) {
                        error_str.?.* = try lexer.error_desc(gpa, txt, "Unexpected token", token.row, token.col);
                    }
                    return error.UnexpectedToken;
                },
            },
            .handler => switch (token.format) {
                .COMMENT => continue,

                .LCURLY => {
                    state = .func_group;
                },
                .ID => {
                    func_name = token;
                    state = .func;
                },
                .EOL, .VOID => {
                    // Empty handler: the signal is consumed without calling anything.
                    state = .start;
                },
                else => {
                    if (error_str != null) {
                        error_str.?.* = try lexer.error_desc(gpa, txt, "Unexpected token", token.row, token.col);
                    }
                    return error.UnexpectedToken;
                },
            },
            .func => switch (token.format) {
                .PARAM => {
                    func_param = token;
                    try add_func_to_guard(gpa, guard, func_name, func_param, lists);
                    state = .start;
                },
                else => {
                    // Function without parentheses, e.g. "K/ chsm_defer".
                    try add_func_to_guard(gpa, guard, func_name, empty, lists);
                    state = .start;
                    continue :sw .start;
                },
            },
            .guard => switch (token.format) {
                .COMMENT => continue,

                .ID => {
                    guard_name = token;
                    state = .guard_param;
                },
                .NOT => {
                    guard_neg = true;
                },
                .VOID => {
                    if (error_str != null) {
                        error_str.?.* = try lexer.error_desc(gpa, txt, "Expected function call", token.row, token.col);
                    }
                    return error.UnexpectedEndOfInput;
                },
                else => {
                    if (error_str != null) {
                        error_str.?.* = try lexer.error_desc(gpa, txt, "Unexpected token", token.row, token.col);
                    }
                    return error.UnexpectedToken;
                },
            },
            .guard_param => switch (token.format) {
                .COMMENT => continue,

                .PARAM => {
                    guard_param = token;
                    state = .expect_rsquare;
                },
                .VOID => {
                    if (error_str != null) {
                        error_str.?.* = try lexer.error_desc(gpa, txt, "Expected function arguments", token.row, token.col);
                    }
                    return error.UnexpectedEndOfInput;
                },
                else => {
                    if (error_str != null) {
                        error_str.?.* = try lexer.error_desc(gpa, txt, "Unexpected token", token.row, token.col);
                    }
                    return error.UnexpectedToken;
                },
            },
            .expect_rsquare => switch (token.format) {
                .COMMENT => continue,

                .RSQUARE => {
                    state = .expect_slash;
                },
                else => {
                    if (error_str != null) {
                        error_str.?.* = try lexer.error_desc(gpa, txt, "Expected ]", token.row, token.col);
                    }
                    return error.UnexpectedEndOfInput;
                },
            },
            .sys_signal => switch (token.format) {
                .COMMENT => continue,

                .SLASH => {
                    guard = signal;
                    guard_neg = false;
                    state = .handler;
                },

                else => {
                    if (error_str != null) {
                        error_str.?.* = try lexer.error_desc(gpa, txt, "Expected /", token.row, token.col);
                    }
                    return error.UnexpectedToken;
                },
            },
            .expect_slash => switch (token.format) {
                .COMMENT => continue,

                .EOL, .VOID => {
                    guard = try add_guard_to_signal(gpa, signal, guard_name, guard_param, guard_neg, false, target, target_title, lca, lists);
                    guard_neg = false;
                    state = .start;
                },

                .SLASH => {
                    guard = try add_guard_to_signal(gpa, signal, guard_name, guard_param, guard_neg, false, target, target_title, lca, lists);
                    guard_neg = false;
                    state = .handler;
                },

                .SLASH_PLUS => {
                    guard = try add_guard_to_signal(gpa, signal, guard_name, guard_param, guard_neg, true, target, target_title, lca, lists);
                    guard_neg = false;
                    state = .handler;
                },
                else => {
                    if (error_str != null) {
                        error_str.?.* = try lexer.error_desc(gpa, txt, "Expected /", token.row, token.col);
                    }
                    return error.UnexpectedToken;
                },
            },
            .func_group => switch (token.format) {
                .COMMENT => continue,

                .EOL => continue,
                .RCURLY => {
                    state = .start;
                },
                .ID => {
                    func_name = token;
                    state = .func_group_param;
                },
                .VOID => {
                    if (error_str != null) {
                        error_str.?.* = try lexer.error_desc(gpa, txt, "Expected function call", token.row, token.col);
                    }
                    return error.UnexpectedEndOfInput;
                },
                else => {
                    if (error_str != null) {
                        error_str.?.* = try lexer.error_desc(gpa, txt, "Unexpected token", token.row, token.col);
                    }
                    return error.UnexpectedToken;
                },
            },
            .func_group_param => switch (token.format) {
                .PARAM => {
                    func_param = token;
                    try add_func_to_guard(gpa, guard, func_name, func_param, lists);
                    state = .func_group;
                },
                else => {
                    // Function without parentheses inside a group.
                    try add_func_to_guard(gpa, guard, func_name, empty, lists);
                    state = .func_group;
                    continue :sw .func_group;
                },
            },
            // else => {
            //     if (error_str != null) {
            //         error_str.?.* = try lexer.error_desc(gpa, txt, "Functionality not yet implemented", token.row, token.col);
            //     }
            //     return error.NotImplemented;
            // },
        }
    }

    if (!produced and target.len > 0) {
        // Unlabeled transition: an unconditional completion transition.
        _ = try add_guard_to_signal(gpa, object, empty, empty, false, false, target, target_title, lca, lists);
    }
}

const EMPTY_STATE =
    \\{
    \\    "signals": {},
    \\    "sys_signals": {
    \\        "entry": {
    \\            "funcs": [],
    \\            "target": "",
    \\            "target_title": "",
    \\            "lca": ""},
    \\        "exit": {
    \\            "funcs": [],
    \\            "target": "",
    \\            "target_title": "",
    \\            "lca": ""},
    \\        "init": {
    \\            "funcs": [],
    \\            "target": "",
    \\            "target_title": "",
    \\            "lca": ""
    \\        }
    \\    },
    \\    "guards": {},
    \\    "parent": "",
    \\    "children": [],
    \\    "title": "",
    \\    "type": "",
    \\    "initial": ""
    \\}
;

const EMPTY_LISTS =
    \\{
    \\    "user_funcs": [],
    \\    "user_guards": [],
    \\    "user_signals": [],
    \\    "user_inc_funcs": [],
    \\    "user_inc_guards": []
    \\}
;

fn write(v: Value, io: std.Io, path: []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);

    var write_buf: [4096]u8 = undefined;
    var file_writer = file.writer(io, &write_buf);

    var write_stream: std.json.Stringify = .{
        .writer = &file_writer.interface,
        .options = .{ .whitespace = .indent_2 },
    };
    try write_stream.write(v);
    try file_writer.interface.flush();
}

const TEST_TXT1 =
    \\ // Comment
    \\ SIG1 [guard1(guard_param1)]/ sig1_func(sig1_param)
    \\ SIG3/ sig3_func(sig3_param) // Some comment
    \\ SIG3 [sig3_guard(s3g_param)]/+ sig3g_func(sig3
    \\ param)
    \\ // More comment
    \\ SIG4/ {sig4_func1(); sig4_func2(sig4_param2, "hello")}
    \\ [nosig_guard("nosig")]
    \\ SIG2 [not guard2()]
;

const EXPECTED_JSON = @embedFile("test_data/parser_test_expected.json");

pub fn json_equal(a: std.json.Value, b: std.json.Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b))
        return false;

    return switch (a) {
        .null => true,

        .bool => |a_value| a_value == b.bool,

        .integer => |a_value| a_value == b.integer,

        .float => |a_value| a_value == b.float,

        .number_string => |a_value| std.mem.eql(u8, a_value, b.number_string),

        .string => |a_value| std.mem.eql(u8, a_value, b.string),

        .array => |a_array| blk: {
            const b_array = b.array;

            if (a_array.items.len != b_array.items.len)
                break :blk false;

            for (a_array.items, b_array.items) |a_item, b_item| {
                if (!json_equal(a_item, b_item))
                    break :blk false;
            }

            break :blk true;
        },

        .object => |a_object| blk: {
            const b_object = b.object;

            if (a_object.count() != b_object.count())
                break :blk false;

            var it = a_object.iterator();

            while (it.next()) |entry| {
                const key = entry.key_ptr.*;
                const a_value = entry.value_ptr.*;

                const b_value = b_object.get(key) orelse
                    break :blk false;

                if (!json_equal(a_value, b_value))
                    break :blk false;
            }

            break :blk true;
        },
    };
}

test "parser: 1" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const gpa = arena.allocator();

    var state = (try std.json.parseFromSlice(std.json.Value, gpa, EMPTY_STATE, .{})).value;

    var lists = (try std.json.parseFromSlice(std.json.Value, gpa, EMPTY_LISTS, .{})).value;

    var error_str: []const u8 = "";

    parse(gpa, TEST_TXT1, &error_str, &state, "state_0", "C", "", &lists) catch |err| {
        std.debug.print("{s}\n", .{error_str});
        return err;
    };

    const expected = (try std.json.parseFromSlice(std.json.Value, gpa, EXPECTED_JSON, .{})).value;

    try std.testing.expect(json_equal(expected, state));

    const user_signals = lists.object.get("user_signals").?.array.items;
    try std.testing.expectEqual(4, user_signals.len);
    for ([_][]const u8{ "SIG1", "SIG3", "SIG4", "SIG2" }, user_signals) |e, a| {
        try std.testing.expectEqualStrings(e, a.string);
    }
}

fn expectFuncs(expected: []const [2][]const u8, funcs: Value) !void {
    try std.testing.expectEqual(expected.len, funcs.array.items.len);
    for (expected, funcs.array.items) |e, f| {
        try std.testing.expectEqualStrings(e[0], f.array.items[0].string);
        try std.testing.expectEqualStrings(e[1], f.array.items[1].string);
    }
}

test "parser: legacy syntax" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    var state = (try std.json.parseFromSlice(Value, gpa, EMPTY_STATE, .{})).value;
    var lists = (try std.json.parseFromSlice(Value, gpa, EMPTY_LISTS, .{})).value;
    var error_str: []const u8 = "";

    const txt =
        \\entry/
        \\exit/ {
        \\    f1(a);
        \\    f2
        \\}
        \\K/ chsm_defer
        \\L/ chsm_defer // comment
        \\M/
        \\N
    ;

    parse(gpa, txt, &error_str, &state, "", "", "", &lists) catch |err| {
        std.debug.print("{s}\n", .{error_str});
        return err;
    };

    const sys = state.object.get("sys_signals").?;
    try expectFuncs(&.{}, sys.object.get("entry").?.object.get("funcs").?);
    try expectFuncs(&.{ .{ "f1", "a" }, .{ "f2", "" } }, sys.object.get("exit").?.object.get("funcs").?);

    const signals = state.object.get("signals").?;
    for ([_][]const u8{ "K", "L" }) |sig| {
        const g = signals.object.get(sig).?.object.get("guards").?.object.get("").?;
        try expectFuncs(&.{.{ "chsm_defer", "" }}, g.object.get("funcs").?);
    }
    for ([_][]const u8{ "M", "N" }) |sig| {
        const g = signals.object.get(sig).?.object.get("guards").?.object.get("").?;
        try expectFuncs(&.{}, g.object.get("funcs").?);
    }
}

test "parser: [g()] and [not g()] are different guards" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    var state = (try std.json.parseFromSlice(Value, gpa, EMPTY_STATE, .{})).value;
    var lists = (try std.json.parseFromSlice(Value, gpa, EMPTY_LISTS, .{})).value;
    var error_str: []const u8 = "";

    const txt =
        \\SIG [not g(x)]/ a()
        \\SIG [g(x)]/ b()
        \\[not h()]/ c()
        \\[h()]/ d()
    ;

    parse(gpa, txt, &error_str, &state, "", "", "", &lists) catch |err| {
        std.debug.print("{s}\n", .{error_str});
        return err;
    };

    const sig_guards = state.object.get("signals").?.object.get("SIG").?.object.get("guards").?;
    const completion = state.object.get("guards").?;
    for ([_]struct { Value, []const u8, bool, []const u8 }{
        .{ sig_guards, "not g(x)", true, "a" },
        .{ sig_guards, "g(x)", false, "b" },
        .{ completion, "not h()", true, "c" },
        .{ completion, "h()", false, "d" },
    }) |case| {
        const guards, const key, const neg, const func = case;
        try std.testing.expectEqual(2, guards.object.count());
        const g = guards.object.get(key).?;
        try std.testing.expectEqual(neg, g.object.get("guard_neg").?.bool);
        try expectFuncs(&.{.{ func, "" }}, g.object.get("funcs").?);
    }

    // The guard function is listed once, without the "not".
    var count: usize = 0;
    for (lists.object.get("user_inc_guards").?.array.items) |name| {
        if (std.mem.eql(u8, name.string, "g")) count += 1;
    }
    try std.testing.expectEqual(1, count);
}

// test "parser: 2" {
//     var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
//     defer arena.deinit();

//     const gpa = arena.allocator();

//     var state = (try std.json.parseFromSlice(std.json.Value, gpa, EMPTY_STATE, .{})).value;

//     var error_str: []const u8 = "";

//     parse(gpa, "entry/ print(\"A\")", &error_str, &state, "state_0", "C", "normal") catch |err| {
//         std.debug.print("{s}\n", .{error_str});
//         return err;
//     };
// }

// test "parser: 3" {
//     var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
//     defer arena.deinit();

//     const gpa = arena.allocator();

//     var state = (try std.json.parseFromSlice(std.json.Value, gpa, EMPTY_STATE, .{})).value;

//     var error_str: []const u8 = "";

//     parse(gpa, "[timeout(3)]", &error_str, &state, "state_0", "C", "normal") catch |err| {
//         std.debug.print("{s}\n", .{error_str});
//         return err;
//     };
//     try write(state, std.testing.io, "d:\\test\\zig\\zhsm\\junk\\parser_test3.json");
// }
