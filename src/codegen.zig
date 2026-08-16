const std = @import("std");

const EMPTY_STATE =
    \\{
    \\    "signals": {},
    \\    "sys_signals": {
    \\        "entry": {},
    \\        "exit": {},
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

    fn copy_states(self: *IR, allocator: std.mem.Allocator, src_states: std.json.Value) !void {
        const states_value = self.data.object.getPtr("states") orelse
            return error.MissingStates;

        if (states_value.* != .object)
            return error.StatesFormatError;

        const dst_states = &states_value.object;

        var it = src_states.object.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            _ = entry.value_ptr.*;

            try dst_states.put(allocator, key, try self.empty_state(allocator));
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

test "generate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const gpa = arena.allocator();

    const cwd = std.Io.Dir.cwd();

    const content = try cwd.readFileAlloc(std.testing.io, "d:\\test\\zig\\zgui\\junk\\tutorial.json", gpa, .unlimited);

    const json = try std.json.parseFromSlice(std.json.Value, gpa, content, .{});
    defer json.deinit();

    var ir: IR = try IR.init(gpa);
    try ir.process(gpa, json.value);

    try ir.write(std.testing.io, "d:\\test\\zig\\zgui\\junk\\gen.json");
}
