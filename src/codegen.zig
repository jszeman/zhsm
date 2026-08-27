const std = @import("std");
const parser = @import("parser.zig");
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

    fn empty_state(self: *IR, gpa: std.mem.Allocator) !std.json.Value {
        _ = self;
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

        const dst_states = &states_value.object;

        try dst_states.put(gpa, "__top__", try self.empty_state(gpa));

        var it = src_states.object.iterator();

        var error_str: []const u8 = "";

        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const src_state = entry.value_ptr.*;

            const state_type = src_state.object.get("type") orelse return error.MissingStateType;
            if (!std.mem.eql(u8, "normal", state_type.string)) continue;

            try dst_states.put(gpa, key, try self.empty_state(gpa));
            const dst_state = dst_states.getPtr(key).?;
            try dst_state.*.object.put(gpa, "title", src_state.object.get("title").?);

            const txt_array = src_state.object.get("text") orelse return error.MissingText;

            const txt = try concat_string_array(gpa, txt_array);

            parser.parse(gpa, txt, &error_str, dst_state, "", "", "normal") catch |err| {
                std.debug.print("{s}", .{error_str});
                return err;
            };

            //gpa.free(txt);
        }
    }

    fn add_transitions_to_states(self: *IR, gpa: Allocator, src: Value) !void {
        const connectors = src.object.get("connectors") orelse return error.MissingConnectors;
        var conn_map: std.StringHashMap([]const u8) = .init(gpa);
        var it = connectors.object.iterator();

        while (it.next()) |entry| {
            const name = entry.key_ptr.*;
            const conn = entry.value_ptr.*;

            const parent = conn.object.get("parent").?.string;
            try conn_map.put(name, parent);
        }

        const states = self.data.object.get("states").?;
        const src_states = src.object.get("states").?;

        const transitions = src.object.get("transitions") orelse return error.MissingTransitions;
        it = transitions.object.iterator();

        var error_str: []const u8 = "";

        while (it.next()) |entry| {
            const tr = entry.value_ptr.*;

            const start = tr.object.get("start").?.string;
            const end = tr.object.get("end").?.string;
            const target_state_id = conn_map.get(end).?;
            const target_state = states.object.get(target_state_id).?;
            const target_title = target_state.object.get("title").?.string;
            const parent_state_id = conn_map.get(start).?;

            if (states.object.getPtr(parent_state_id)) |parent_state| {
                const label = tr.object.get("label").?.string;

                parser.parse(gpa, label, &error_str, parent_state, target_state_id, target_title, "normal") catch |err| {
                    std.debug.print("{s}", .{error_str});
                    return err;
                };
            } else {
                const src_parent = src_states.object.get(parent_state_id).?;
                const parent_type = src_parent.object.get("type").?.string;
                if (std.mem.eql(u8, "initial", parent_type)) {
                    const parent_id = src_parent.object.get("parent").?.string;
                    const dst_parent = states.object.get(parent_id).?;
                    const parent_sys_signals = dst_parent.object.get("sys_signals").?;
                    const parent_init = parent_sys_signals.object.getPtr("init").?;
                    try parent_init.*.object.put(gpa, "target", .{ .string = target_state_id });
                    try parent_init.*.object.put(gpa, "target_title", .{ .string = target_title });
                }
            }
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

test "codegen: 1" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const gpa = arena.allocator();

    const cwd = std.Io.Dir.cwd();

    const content = try cwd.readFileAlloc(std.testing.io, "d:\\test\\zig\\zhsm\\junk\\tutorial.json", gpa, .unlimited);

    const json = try std.json.parseFromSlice(std.json.Value, gpa, content, .{});
    defer json.deinit();

    var ir: IR = try IR.init(gpa);
    try ir.process(gpa, json.value);

    try ir.write(std.testing.io, "d:\\test\\zig\\zhsm\\junk\\gen.json");
}
