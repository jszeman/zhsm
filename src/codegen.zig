const std = @import("std");
const parser = @import("parser.zig");
const jinja = @import("vibe_jinja");

const Value = std.json.Value;
const Allocator = std.mem.Allocator;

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

const FuncCall = struct {
    name: []const u8,
    params: []const u8,
};

const FuncList = std.ArrayList(FuncCall);

pub const IR = struct {
    data: std.json.Value,

    pub fn init(allocator: std.mem.Allocator) !IR {
        var res: IR = .{ .data = .{ .object = .{} } };
        try res.data.object.put(allocator, "states", .{ .object = .{} });
        try res.data.object.put(allocator, "user_funcs", .{ .array = .init(allocator) });
        try res.data.object.put(allocator, "user_guards", .{ .array = .init(allocator) });
        try res.data.object.put(allocator, "user_signals", .{ .array = .init(allocator) });
        try res.data.object.put(allocator, "user_inc_funcs", .{ .array = .init(allocator) });
        try res.data.object.put(allocator, "user_inc_guards", .{ .array = .init(allocator) });
        try res.data.object.put(allocator, "notes", .{ .object = .{} });
        try res.data.object.put(allocator, "template_params", .{ .object = .{} });
        return res;
    }

    pub fn deinit(self: *IR, allocator: std.mem.Allocator) void {
        self.data.object.deinit(allocator);
    }

    fn empty_state(gpa: std.mem.Allocator) !std.json.Value {
        const state = try std.json.parseFromSlice(std.json.Value, gpa, EMPTY_STATE, .{});

        return state.value;
    }

    fn concat_string_array(
        allocator: std.mem.Allocator,
        value: std.json.Value,
    ) ![]u8 {
        if (value != .array)
            return error.ExpectedArray;

        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(allocator);

        for (value.array.items) |item| {
            if (item != .string)
                return error.ExpectedString;

            try result.appendSlice(allocator, item.string);
        }

        return result.toOwnedSlice(allocator);
    }

    fn copy_states(self: *IR, gpa: std.mem.Allocator, src_states: std.json.Value) !void {
        const states_value = self.data.object.getPtr("states") orelse
            return error.MissingStates;

        if (states_value.* != .object)
            return error.StatesFormatError;

        const dst_states = &states_value.*;

        try dst_states.*.object.put(gpa, "__top__", try IR.empty_state(gpa));

        var it = src_states.object.iterator();

        var error_str: []const u8 = "";

        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const src_state = entry.value_ptr.*;

            IR.copy_state(gpa, key, src_state, dst_states, &self.data, &error_str) catch |err| {
                std.debug.print("{s}", .{error_str});
                return err;
            };
        }
    }

    fn copy_state(
        gpa: Allocator,
        name: []const u8,
        src_state: Value,
        dst_states: *Value,
        lists: *Value,
        error_str: *[]const u8,
    ) !void {
        const state_type = src_state.object.get("type") orelse return error.MissingStateType;
        if (!std.mem.eql(u8, "normal", state_type.string)) return;

        try dst_states.*.object.put(gpa, name, try IR.empty_state(gpa));
        const dst_state = dst_states.*.object.getPtr(name).?;
        const title = src_state.object.get("title").?;
        var title_str = title.string;
        var state_type_str: []const u8 = "normal";
        if (std.mem.endsWith(u8, title_str, "()")) {
            state_type_str = "call";
            title_str.len -= 2;
        }
        try dst_state.*.object.put(gpa, "title", .{ .string = title_str });
        try dst_state.*.object.put(gpa, "parent", src_state.object.get("parent").?);
        try dst_state.*.object.put(gpa, "type", .{ .string = state_type_str });

        const txt_array = src_state.object.get("text") orelse return error.MissingText;

        const txt = try concat_string_array(gpa, txt_array);

        try parser.parse(gpa, txt, error_str, dst_state, "", "", "normal", lists);
    }

    fn get_connector_map(gpa: Allocator, src: Value) !std.StringHashMap([]const u8) {
        const connectors = src.object.get("connectors") orelse return error.MissingConnectors;
        var conn_map: std.StringHashMap([]const u8) = .init(gpa);
        var it = connectors.object.iterator();

        while (it.next()) |entry| {
            const name = entry.key_ptr.*;
            const conn = entry.value_ptr.*;

            const parent = conn.object.get("parent").?.string;
            try conn_map.put(name, parent);
        }

        return conn_map;
    }

    fn find_exit_path(self: *IR, gpa: Allocator, start_id: []const u8) !std.ArrayList([]const u8) {
        var result: std.ArrayList([]const u8) = try .initCapacity(gpa, 8);
        const states = self.data.object.get("states").?;
        var state_id = start_id;

        while (states.object.get(state_id)) |state| {
            try result.append(gpa, state_id);
            const parent = state.object.get("parent") orelse break;
            state_id = parent.string;
        }

        return result;
    }

    fn find_lca(self: *IR, gpa: Allocator, state_a_id: []const u8, state_b_id: []const u8) !?[]const u8 {
        var a_exit = try self.find_exit_path(gpa, state_a_id);
        var b_exit = try self.find_exit_path(gpa, state_b_id);

        var lca: ?[]const u8 = null;

        while (a_exit.items.len > 0 and b_exit.items.len > 0) {
            const a = a_exit.pop().?;
            const b = b_exit.pop().?;
            if (std.mem.eql(u8, a, b)) lca = a;
        }

        return lca;
    }

    fn add_exit_funcs(self: *IR, start_id: []const u8, lca: []const u8, list: *Value) !void {
        const states = self.data.object.get("states").?;
        var state_id = start_id;

        while (states.object.get(state_id)) |state| {
            const exit_sig = IR.get_exit_sig(state);
            try IR.copy_signal_funcs(exit_sig, list);
            const parent = state.object.get("parent") orelse break;
            state_id = parent.string;
            if (std.mem.eql(u8, lca, state_id)) break;
        }
    }

    fn add_entry_funcs(self: *IR, gpa: Allocator, target_id: []const u8, lca: []const u8, list: *Value) !void {
        const states = self.data.object.get("states").?;
        var exit_path = try self.find_exit_path(gpa, target_id);

        // Remove all entries including and above the LCA
        while (exit_path.pop()) |state_id| {
            if (std.mem.eql(u8, lca, state_id)) break;
        }

        while (exit_path.pop()) |state_id| {
            const state = states.object.get(state_id).?;
            const entry_sig = IR.get_entry_sig(state);
            try IR.copy_signal_funcs(entry_sig, list);
        }
    }

    fn add_transitions_to_states(self: *IR, gpa: Allocator, src: Value) !void {
        const conn_map = try IR.get_connector_map(gpa, src);

        const states = self.data.object.get("states").?;
        const src_states = src.object.get("states").?;

        const transitions = src.object.get("transitions") orelse return error.MissingTransitions;
        var it = transitions.object.iterator();

        var error_str: []const u8 = "";

        while (it.next()) |entry| {
            const tr = entry.value_ptr.*;

            const start = tr.object.get("start").?.string;
            const end = tr.object.get("end").?.string;
            const target_state_id = conn_map.get(end).?;
            const target_state = states.object.get(target_state_id).?;
            const target_title = target_state.object.get("title").?.string;
            const parent_state_id = conn_map.get(start).?;

            // Initial states are not copied, so if the parent is not in the list,
            // it must be an initial transition.
            if (states.object.getPtr(parent_state_id)) |parent_state| {
                const label = tr.object.get("label").?.string;

                parser.parse(gpa, label, &error_str, parent_state, target_state_id, target_title, "normal", &self.data) catch |err| {
                    std.debug.print("{s}", .{error_str});
                    return err;
                };
            } else {
                try IR.add_initial_transition(gpa, parent_state_id, target_state_id, target_title, src_states, states);
            }
        }
    }

    fn get_sys_sig(state: Value, sig: []const u8) Value {
        const sys_signals = state.object.get("sys_signals").?;
        return sys_signals.object.get(sig).?;
    }

    fn get_init_sig(state: Value) Value {
        return IR.get_sys_sig(state, "init");
    }

    fn get_entry_sig(state: Value) Value {
        return IR.get_sys_sig(state, "entry");
    }

    fn get_exit_sig(state: Value) Value {
        return IR.get_sys_sig(state, "exit");
    }

    fn copy_signal_funcs(sig: Value, list: *Value) !void {
        const funcs = sig.object.get("funcs").?;

        for (funcs.array.items) |func| {
            try list.*.array.append(func);
        }
    }

    fn get_init_funcs(
        self: *IR,
        state_id: []const u8,
        func_list: *Value,
    ) ![]const u8 {
        const states = self.data.object.get("states").?;
        const start_state = states.object.get(state_id).?;

        var init_sig = IR.get_init_sig(start_state);
        try IR.copy_signal_funcs(init_sig, func_list);
        var next_state_id = init_sig.object.get("target").?.string;

        var real_target_id = state_id;

        while (states.object.get(next_state_id)) |state| {
            real_target_id = next_state_id;
            const entry_sig = IR.get_entry_sig(state);
            try IR.copy_signal_funcs(entry_sig, func_list);

            init_sig = IR.get_init_sig(state);
            try IR.copy_signal_funcs(init_sig, func_list);
            const target_state_id = init_sig.object.get("target").?;

            next_state_id = target_state_id.string;
        }

        return real_target_id;
    }

    fn add_initial_transition(
        gpa: Allocator,
        parent_state_id: []const u8,
        target_state_id: []const u8,
        target_title: []const u8,
        src_states: Value,
        dst_states: Value,
    ) !void {
        const src_parent = src_states.object.get(parent_state_id).?;
        const parent_type = src_parent.object.get("type").?.string;
        if (std.mem.eql(u8, "initial", parent_type)) {
            const parent_id = src_parent.object.get("parent").?.string;
            const dst_parent = dst_states.object.get(parent_id).?;
            const parent_sys_signals = dst_parent.object.get("sys_signals").?;
            const parent_init = parent_sys_signals.object.getPtr("init").?;
            try parent_init.*.object.put(gpa, "target", .{ .string = target_state_id });
            try parent_init.*.object.put(gpa, "target_title", .{ .string = target_title });
        }
    }

    pub fn process(self: *IR, allocator: std.mem.Allocator, src: std.json.Value) !void {
        if (src != .object) return error.InvalidDesignFormat;
        const root = src.object;

        const data = root.get("data") orelse return error.MissingDataObj;
        if (data != .object) return error.DataFormatError;

        const states = data.object.get("states") orelse return error.MissingStatesObj;
        if (states != .object) return error.StatesFormatError;

        try self.copy_states(allocator, states);

        try self.add_transitions_to_states(allocator, data);

        try self.expand_transitions(allocator);

        try self.add_top_init_functions(allocator);

        try self.add_children_to_states();

        try self.add_target_types_to_guards(allocator);

        try self.flatten(allocator);

        try self.remove_complex_states(allocator);
    }

    fn add_target_type_to_guard(gpa: Allocator, guard: *Value, states: Value) !void {
        const target_id = guard.*.object.get("target").?.string;

        if (target_id.len == 0) return;

        const target_state = states.object.get(target_id).?;
        const target_type = target_state.object.get("type").?;

        try guard.*.object.put(gpa, "target_type", target_type);
    }

    fn add_target_types_to_guards(self: *IR, gpa: Allocator) !void {
        const states = self.data.object.get("states").?;
        var state_it = states.object.iterator();

        while (state_it.next()) |state_entry| {
            const state = state_entry.value_ptr.*;
            const signals = state.object.get("signals").?;
            var sig_it = signals.object.iterator();
            while (sig_it.next()) |sig_entry| {
                const signal = sig_entry.value_ptr.*;
                const guards = signal.object.get("guards").?;
                var guard_it = guards.object.iterator();
                while (guard_it.next()) |guard_entry| {
                    const guard = guard_entry.value_ptr;
                    try IR.add_target_type_to_guard(gpa, guard, states);
                }
            }

            const guards = state.object.get("guards").?;
            var guard_it = guards.object.iterator();
            while (guard_it.next()) |guard_entry| {
                const guard = guard_entry.value_ptr;
                try IR.add_target_type_to_guard(gpa, guard, states);
            }
        }
    }

    fn remove_complex_states(self: *IR, gpa: Allocator) !void {
        var states = self.data.object.getPtr("states").?;
        const state_ids = try gpa.dupe([]const u8, states.object.keys());

        for (state_ids) |state_id| {
            if (std.mem.eql(u8, "__top__", state_id)) continue;

            const state = states.object.get(state_id).?;
            const children = state.object.get("children").?;
            const state_type = state.object.get("type").?.string;
            if ((children.array.items.len > 0) or
                (std.mem.eql(u8, "call", state_type)))
            {
                _ = states.object.swapRemove(state_id);
            }
        }
    }

    fn add_child(self: *IR, parent_id: []const u8, child_id: []const u8) !void {
        const states = self.data.object.get("states").?;
        const parent = states.object.get(parent_id) orelse return;
        var children = parent.object.getPtr("children").?;
        try children.array.append(.{ .string = child_id });
    }

    fn add_children_to_states(self: *IR) !void {
        const states = self.data.object.get("states").?;
        var state_it = states.object.iterator();

        while (state_it.next()) |state_entry| {
            const state_id = state_entry.key_ptr.*;
            const state = state_entry.value_ptr.*;
            const parent_id = state.object.get("parent").?.string;
            try self.add_child(parent_id, state_id);
        }
    }

    fn merge_signals(gpa: Allocator, src_sig: Value, dst_sig: *Value) !void {
        var guards_it = src_sig.object.iterator();

        while (guards_it.next()) |entry| {
            const guard_name = entry.key_ptr.*;
            const guard = entry.value_ptr.*;

            if (dst_sig.*.object.contains(guard_name)) continue;

            try dst_sig.object.put(gpa, guard_name, guard);
        }
    }

    fn add_handlers_to_child(gpa: Allocator, parent: Value, child: Value) !void {
        const parent_signals = parent.object.get("signals").?;
        var parent_signals_it = parent_signals.object.iterator();
        const child_signals = child.object.getPtr("signals").?;

        while (parent_signals_it.next()) |entry| {
            const sig_name = entry.key_ptr.*;
            const sig = entry.value_ptr.*;
            //std.debug.print("    Signal: {s}\n", .{sig_name});

            if (!child_signals.*.object.contains(sig_name)) {
                try child_signals.*.object.put(gpa, sig_name, sig);
            } else {
                const child_sig = child_signals.*.object.getPtr(sig_name).?;
                try IR.merge_signals(gpa, sig, child_sig);
            }
        }

        const parent_guards = parent.object.get("guards").?;
        var parent_guards_it = parent_guards.object.iterator();
        const child_guards = child.object.getPtr("guards").?;

        while (parent_guards_it.next()) |entry| {
            const guard_name = entry.key_ptr.*;
            const guard = entry.value_ptr.*;
            //std.debug.print("    Guard: {s}\n", .{guard_name});

            if (child_guards.*.object.contains(guard_name)) continue;

            try child_guards.object.put(gpa, guard_name, guard);
        }
    }

    fn add_handlers_to_children(self: *IR, gpa: Allocator, state: Value) !void {
        const states = self.data.object.get("states").?;
        const children = state.object.get("children").?;
        for (children.array.items) |child_id| {
            //std.debug.print("Add handlers to child: {s}\n", .{child_id.string});
            const child = states.object.get(child_id.string).?;
            try IR.add_handlers_to_child(gpa, state, child);
            try self.add_handlers_to_children(gpa, child);
        }
    }

    /// Go through the state tree starting from __top__ and add event handlers
    /// from parents to children.
    fn flatten(self: *IR, gpa: Allocator) !void {
        const states = self.data.object.get("states").?;
        const top = states.object.get("__top__").?;
        try self.add_handlers_to_children(gpa, top);
    }

    fn expand_transitions(self: *IR, gpa: Allocator) !void {
        const states = self.data.object.get("states").?;
        var state_it = states.object.iterator();

        while (state_it.next()) |state_entry| {
            const state_id = state_entry.key_ptr.*;
            const state = state_entry.value_ptr.*;
            const signals = state.object.get("signals").?;
            var sig_it = signals.object.iterator();
            while (sig_it.next()) |sig_entry| {
                const signal = sig_entry.value_ptr.*;
                const guards = signal.object.get("guards").?;
                var guard_it = guards.object.iterator();
                while (guard_it.next()) |guard_entry| {
                    const guard = guard_entry.value_ptr;
                    const target_id = guard.object.get("target").?.string;
                    if (target_id.len == 0) continue;

                    const funcs = guard.*.object.getPtr("funcs").?;
                    const lca = try self.find_lca(gpa, state_id, target_id) orelse return error.NoLCA;
                    try self.add_exit_funcs(state_id, lca, funcs);
                    try self.add_entry_funcs(gpa, target_id, lca, funcs);
                    const real_target_id = try self.get_init_funcs(target_id, funcs);
                    const real_target = states.object.get(real_target_id).?;
                    const real_target_title = real_target.object.get("title").?;
                    try guard.*.object.put(gpa, "target", .{ .string = real_target_id });
                    try guard.*.object.put(gpa, "target_title", real_target_title);
                    try guard.*.object.put(gpa, "lca", .{ .string = lca });
                }
            }
        }
    }

    fn add_top_init_functions(self: *IR, gpa: Allocator) !void {
        const states = self.data.object.get("states").?;
        const top: Value = states.object.get("__top__").?;
        var init_sig = IR.get_init_sig(top);
        const funcs = init_sig.object.getPtr("funcs").?;
        const target = try self.get_init_funcs("__top__", funcs);
        const target_state = states.object.get(target).?;
        const target_title = target_state.object.get("title").?;
        try init_sig.object.put(gpa, "target", .{ .string = target });
        try init_sig.object.put(gpa, "target_title", target_title);
    }

    pub fn write(self: *IR, io: std.Io, path: []const u8) !void {
        const file = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer file.close(io);

        var write_buf: [4096]u8 = undefined;
        var file_writer = file.writer(io, &write_buf);

        var write_stream: std.json.Stringify = .{
            .writer = &file_writer.interface,
            .options = .{ .whitespace = .indent_2 },
        };
        try write_stream.write(self.data);
        try file_writer.interface.flush();
    }
};

test {
    // Pull in the tests of the modules codegen depends on.
    _ = parser;
    // Not a dependency, but its unit tests have no other home yet.
    _ = @import("irdiff.zig");
}

const TUTORIAL_JSON = @embedFile("test_data/tutorial.json");
const PYTHON_TEMPLATE = @embedFile("test_data/python_template.jinja");

fn expectStringList(expected: []const []const u8, actual: Value) !void {
    try std.testing.expect(actual == .array);
    try std.testing.expectEqual(expected.len, actual.array.items.len);
    for (expected, actual.array.items) |e, a| {
        try std.testing.expectEqualStrings(e, a.string);
    }
}

test "codegen: 1" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const gpa = arena.allocator();

    const json = try std.json.parseFromSlice(std.json.Value, gpa, TUTORIAL_JSON, .{});
    defer json.deinit();

    var ir: IR = try IR.init(gpa);
    try ir.process(gpa, json.value);

    try expectStringList(&.{ "SPACE", "ENTER" }, ir.data.object.get("user_signals").?);

    var env = jinja.Environment.init(gpa);
    defer env.deinit();

    const template = try env.fromString(PYTHON_TEMPLATE, "test");

    var vars = std.StringHashMap(jinja.Value).init(gpa);
    defer vars.deinit();
    try vars.put("data", try jinja.json_value.toValue(gpa, ir.data));
    try vars.put("name", .{ .string = "World" });

    var ctx = try jinja.context.Context.init(&env, vars, "test", gpa);
    defer ctx.deinit();

    var compiled = try jinja.compiler.compile(&env, template, "test", gpa);
    defer compiled.deinit();

    const output = try compiled.render(&ctx, gpa);
    defer gpa.free(output);

    try std.testing.expect(std.mem.startsWith(u8, output, "# Generated code"));
}
