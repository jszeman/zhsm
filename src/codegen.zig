const std = @import("std");
const parser = @import("parser.zig");
const lexer = @import("lexer.zig");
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

const TOP = "__top__";

/// The field that caused the last error.MissingField or error.ExpectedObject
/// in this thread, for error messages.
pub threadlocal var error_field: []const u8 = "";

fn field(v: Value, key: []const u8) !Value {
    error_field = key;
    if (v != .object) return error.ExpectedObject;
    return v.object.get(key) orelse error.MissingField;
}

fn fieldPtr(v: *Value, key: []const u8) !*Value {
    error_field = key;
    if (v.* != .object) return error.ExpectedObject;
    return v.object.getPtr(key) orelse error.MissingField;
}

fn str(v: Value, key: []const u8) ![]const u8 {
    const f = try field(v, key);
    return switch (f) {
        .string => |s| s,
        .null => "",
        else => error.ExpectedString,
    };
}

/// Recursively copy a JSON value. Objects and arrays share their storage
/// when a `Value` is copied, so anything that is modified later (inherited
/// guards, for example) must be deep-copied first.
fn deepCopy(gpa: Allocator, v: Value) !Value {
    switch (v) {
        .object => |obj| {
            var res: std.json.ObjectMap = .{};
            try res.ensureTotalCapacity(gpa, obj.count());
            var it = obj.iterator();
            while (it.next()) |entry| {
                res.putAssumeCapacity(entry.key_ptr.*, try deepCopy(gpa, entry.value_ptr.*));
            }
            return .{ .object = res };
        },
        .array => |arr| {
            var res: std.json.Array = try .initCapacity(gpa, arr.items.len);
            for (arr.items) |item| res.appendAssumeCapacity(try deepCopy(gpa, item));
            return .{ .array = res };
        },
        else => return v,
    }
}

const StateTitle = struct {
    name: []const u8,
    params: []const u8,
    is_call: bool,
};

/// Parse a state title. A title is either an identifier ("idle") or a call
/// ("history()", "recall_last_state(self)"), which makes it a call state.
fn parseStateTitle(title: []const u8) !StateTitle {
    const t = std.mem.trimStart(u8, title, " \t\r\n");
    var i: usize = 0;
    while (i < t.len and (std.ascii.isAlphanumeric(t[i]) or t[i] == '_')) : (i += 1) {}
    if (i == 0 or std.ascii.isDigit(t[0])) return error.InvalidStateTitle;

    const name = t[0..i];
    const rem = std.mem.trimStart(u8, t[i..], " \t\r\n");
    if (rem.len == 0 or rem[0] != '(') return .{ .name = name, .params = "", .is_call = false };

    const close = std.mem.indexOfScalar(u8, rem, ')') orelse return error.InvalidStateTitle;
    return .{
        .name = name,
        .params = std.mem.trim(u8, rem[1..close], " \t\r\n"),
        .is_call = true,
    };
}

test "parseStateTitle" {
    const a = try parseStateTitle("idle");
    try std.testing.expectEqualStrings("idle", a.name);
    try std.testing.expect(!a.is_call);

    const b = try parseStateTitle(" recall_last_state( self )");
    try std.testing.expectEqualStrings("recall_last_state", b.name);
    try std.testing.expectEqualStrings("self", b.params);
    try std.testing.expect(b.is_call);

    try std.testing.expectError(error.InvalidStateTitle, parseStateTitle("history(x"));
}

const Step = struct {
    state_id: []const u8,
    sys_signal: []const u8,
};

const Path = std.ArrayList(Step);

/// The object of the drawing that process() failed on, for the GUI.
pub const ErrorLocation = struct {
    /// "state" or "transition" (also for initial transitions).
    kind: []const u8,
    /// The object's id in the drawing, e.g. "state_7" or "trans_3".
    id: []const u8,
    /// Position of a syntax error in the state's text or the label: the
    /// row is the line of the text. Null if the error is not a syntax
    /// error.
    row: ?u32 = null,
    col: ?u32 = null,
};

pub const IR = struct {
    data: std.json.Value,
    /// After process() failed: what is wrong in the drawing and where (for
    /// example a syntax error in a state's text), or "" if not known.
    error_msg: []const u8 = "",
    /// After process() failed: the object error_msg is about, if known.
    error_location: ?ErrorLocation = null,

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
        return std.json.parseFromSliceLeaky(std.json.Value, gpa, EMPTY_STATE, .{});
    }

    fn states(self: *IR) *std.json.ObjectMap {
        return &self.data.object.getPtr("states").?.object;
    }

    fn getState(self: *IR, id: []const u8) !Value {
        return self.states().get(id) orelse error.UnknownState;
    }

    fn getStatePtr(self: *IR, id: []const u8) !*Value {
        return self.states().getPtr(id) orelse error.UnknownState;
    }

    fn parent(self: *IR, id: []const u8) ![]const u8 {
        return str(try self.getState(id), "parent");
    }

    fn hasChildren(state: Value) !bool {
        const children = try field(state, "children");
        return children == .array and children.array.items.len > 0;
    }

    /// Process a drawing ({"data": {...}}) into the IR.
    ///
    /// The passes follow the old Python generator (cgen/hsm/sm.py):
    ///  1. copy all states, parsing their text
    ///  2. add transitions to their source states, computing the LCA
    ///  3. copy parent handlers into leaf states (flattening)
    ///  4. expand transitions of leaf states into function call lists
    ///  5. drop composite states, attach the leaves to __top__
    ///  6. clean up: parent titles, self transitions, initial states, notes
    pub fn process(self: *IR, gpa: std.mem.Allocator, src: std.json.Value) !void {
        const data = try field(src, "data");
        const src_states = try field(data, "states");
        if (src_states != .object) return error.StatesFormatError;

        try self.copy_states(gpa, src_states);
        try self.add_transitions(gpa, data);
        try self.add_parent_signals(gpa);
        try self.process_transitions(gpa);
        try self.delete_non_leaf_states();
        try self.resolve_parent_titles(gpa);
        try self.remove_unnecessary_transitions(gpa);
        try self.remove_initial_states();
        try self.copy_notes(gpa, data);
        self.sort_user_lists();
    }

    fn lessThanString(_: void, a: Value, b: Value) bool {
        return std.mem.lessThan(u8, a.string, b.string);
    }

    /// Sort the collected names so the generated output does not depend on
    /// the order of states and transitions in the drawing.
    fn sort_user_lists(self: *IR) void {
        for ([_][]const u8{ "user_funcs", "user_guards", "user_signals", "user_inc_funcs", "user_inc_guards" }) |key| {
            const list = self.data.object.getPtr(key).?;
            std.mem.sort(Value, list.array.items, {}, lessThanString);
        }
    }

    // ---------------------------------------------------------------------
    // 1. States

    fn copy_states(self: *IR, gpa: Allocator, src_states: Value) !void {
        var it = src_states.object.iterator();
        while (it.next()) |entry| {
            try self.copy_state(gpa, entry.key_ptr.*, entry.value_ptr.*);
        }
        if (!self.states().contains(TOP)) return error.MissingTopState;
    }

    fn copy_state(self: *IR, gpa: Allocator, id: []const u8, src: Value) !void {
        var state = try empty_state(gpa);
        const state_type = try str(src, "type");

        var title: StateTitle = .{ .name = id, .params = "", .is_call = false };
        if (!std.mem.eql(u8, state_type, "initial")) {
            title = parseStateTitle(try str(src, "title")) catch |err| {
                self.error_msg = try std.fmt.allocPrint(gpa, "invalid title in state {s}: \"{s}\"", .{ id, try str(src, "title") });
                self.error_location = .{ .kind = "state", .id = id };
                return err;
            };
        }

        try state.object.put(gpa, "title", .{ .string = title.name });
        try state.object.put(gpa, "parent", .{ .string = try str(src, "parent") });
        try state.object.put(gpa, "children", try deepCopy(gpa, try field(src, "children")));

        if (title.is_call) {
            try state.object.put(gpa, "type", .{ .string = "call" });
            try state.object.put(gpa, "params", .{ .string = title.params });
        } else {
            try state.object.put(gpa, "type", .{ .string = state_type });
            if (std.mem.startsWith(u8, id, "state_")) {
                const num = std.fmt.parseInt(i64, id["state_".len..], 10) catch return error.InvalidStateId;
                try state.object.put(gpa, "num", .{ .integer = num });
            }
        }

        try self.states().put(gpa, id, state);

        const txt = try concat_string_array(gpa, try field(src, "text"));
        var error_str: []const u8 = "";
        lexer.error_pos = null;
        parser.parse(gpa, txt, &error_str, try self.getStatePtr(id), "", "", "", &self.data) catch |err| {
            self.error_msg = try describeError(gpa, err, error_str, "in the text of state {s}", .{title.name});
            self.error_location = locate("state", id);
            return err;
        };
    }

    fn concat_string_array(gpa: Allocator, value: Value) ![]u8 {
        if (value != .array) return error.ExpectedArray;

        var result: std.ArrayList(u8) = .empty;
        for (value.array.items, 0..) |item, i| {
            if (item != .string) return error.ExpectedString;
            if (i > 0) try result.append(gpa, '\n');
            try result.appendSlice(gpa, item.string);
        }
        return result.toOwnedSlice(gpa);
    }

    // ---------------------------------------------------------------------
    // 2. Transitions

    /// True if `id` is a (transitive) child of `composite`. A state is not
    /// inside itself.
    fn is_in(self: *IR, id: []const u8, composite: []const u8) !bool {
        if (std.mem.eql(u8, composite, TOP)) return true;
        if (std.mem.eql(u8, id, TOP)) return false;

        var s = id;
        while (true) {
            const p = try self.parent(s);
            if (p.len == 0 or std.mem.eql(u8, p, TOP)) return false;
            if (std.mem.eql(u8, p, composite)) return true;
            s = p;
        }
    }

    /// Lowest common ancestor of a transition. If the target contains the
    /// source, the target itself is the LCA (local transition). For a self
    /// transition it is the parent, so the state is exited and re-entered.
    fn find_lca(self: *IR, source: []const u8, target: []const u8) ![]const u8 {
        if (try self.is_in(source, target)) return target;

        var s = source;
        while (!try self.is_in(target, s)) {
            s = try self.parent(s);
            if (s.len == 0) return error.NoLCA;
        }
        return s;
    }

    fn add_transitions(self: *IR, gpa: Allocator, data: Value) !void {
        const connectors = try field(data, "connectors");
        const transitions = try field(data, "transitions");
        if (transitions != .object) return error.TransitionsFormatError;

        var it = transitions.object.iterator();
        while (it.next()) |entry| {
            const tr = entry.value_ptr.*;
            const source = try str(try field(connectors, try str(tr, "start")), "parent");
            const target = try str(try field(connectors, try str(tr, "end")), "parent");
            const label = try str(tr, "label");
            const target_title = try str(try self.getState(target), "title");

            var error_str: []const u8 = "";
            lexer.error_pos = null;

            const source_state = try self.getState(source);
            const is_initial = std.mem.eql(u8, try str(source_state, "type"), "initial");
            const result = if (is_initial)
                self.add_initial_transition(gpa, try str(source_state, "parent"), target, target_title, label, &error_str)
            else if (self.find_lca(source, target)) |lca|
                parser.parse(gpa, label, &error_str, try self.getStatePtr(source), target, target_title, lca, &self.data)
            else |err|
                err;

            result catch |err| {
                self.error_msg = if (is_initial)
                    try describeError(gpa, err, error_str, "in the label of the initial transition to {s}", .{target_title})
                else
                    try describeError(gpa, err, error_str, "in the label of the transition {s} -> {s}", .{ try str(source_state, "title"), target_title });
                self.error_location = locate("transition", entry.key_ptr.*);
                return err;
            };
        }
    }

    /// The location of a failed parse of an object's text.
    fn locate(kind: []const u8, id: []const u8) ErrorLocation {
        const pos = lexer.error_pos orelse return .{ .kind = kind, .id = id };
        return .{ .kind = kind, .id = id, .row = pos.row, .col = pos.col };
    }

    /// "<where>: <the parser's description>", or the error's name if the
    /// parser gave none.
    fn describeError(gpa: Allocator, err: anyerror, error_str: []const u8, comptime where: []const u8, args: anytype) ![]const u8 {
        const place = try std.fmt.allocPrint(gpa, where, args);
        if (error_str.len > 0) {
            return std.fmt.allocPrint(gpa, "{s}: {s}", .{ place, std.mem.trimEnd(u8, error_str, "\n") });
        }
        return std.fmt.allocPrint(gpa, "{s}: {t}", .{ place, err });
    }

    /// The initial transition of a composite state becomes its init signal:
    /// all functions of the label are added to the init handler.
    fn add_initial_transition(
        self: *IR,
        gpa: Allocator,
        composite: []const u8,
        target: []const u8,
        target_title: []const u8,
        label: []const u8,
        error_str: *[]const u8,
    ) !void {
        var scratch = try empty_state(gpa);
        try parser.parse(gpa, label, error_str, &scratch, "", "", "", &self.data);

        const state = try self.getStatePtr(composite);
        try state.object.put(gpa, "initial", .{ .string = target });

        const init_sig = try fieldPtr(try fieldPtr(state, "sys_signals"), "init");
        const funcs = try fieldPtr(init_sig, "funcs");
        try collect_funcs(scratch, funcs);

        try init_sig.object.put(gpa, "target", .{ .string = target });
        try init_sig.object.put(gpa, "target_title", .{ .string = target_title });
        try init_sig.object.put(gpa, "lca", .{ .string = "" });
    }

    /// Append every function call found anywhere in a parsed state object.
    fn collect_funcs(v: Value, funcs: *Value) !void {
        switch (v) {
            .object => |obj| {
                if (obj.get("funcs")) |f| {
                    for (f.array.items) |item| try funcs.array.append(item);
                }
                var it = obj.iterator();
                while (it.next()) |entry| {
                    if (std.mem.eql(u8, entry.key_ptr.*, "funcs")) continue;
                    try collect_funcs(entry.value_ptr.*, funcs);
                }
            },
            else => {},
        }
    }

    // ---------------------------------------------------------------------
    // 3. Flattening

    /// Copy the handlers of all ancestors into each normal leaf state. The
    /// state's own handlers (signal + guard) take precedence.
    ///
    /// A handler written with "/+" (extend_super) does not hide the
    /// ancestors' handler for the same signal and guard: their functions run
    /// first, outermost ancestor first, then the state's own functions. The
    /// chain continues upwards as long as the ancestor's handler uses "/+"
    /// too; an ancestor without the handler is skipped.
    fn add_parent_signals(self: *IR, gpa: Allocator) !void {
        var it = self.states().iterator();
        while (it.next()) |entry| {
            const state = entry.value_ptr;
            if (try hasChildren(state.*)) continue;
            if (!std.mem.eql(u8, try str(state.*, "type"), "normal")) continue;

            // "<signal>\n<guard>" -> still extending ancestors' functions.
            var extending: std.StringHashMapUnmanaged(bool) = .empty;
            defer extending.deinit(gpa);

            var parent_id = try str(state.*, "parent");
            while (parent_id.len > 0) {
                const p = try self.getState(parent_id);
                try merge_handlers(gpa, p, state, &extending);
                parent_id = try str(p, "parent");
            }
        }
    }

    fn merge_guards(
        gpa: Allocator,
        signal: []const u8,
        src: Value,
        dst: *Value,
        extending: *std.StringHashMapUnmanaged(bool),
    ) !void {
        var it = src.object.iterator();
        while (it.next()) |entry| {
            const parent_guard = entry.value_ptr.*;
            const child_guard = dst.object.getPtr(entry.key_ptr.*) orelse {
                try dst.object.put(gpa, entry.key_ptr.*, try deepCopy(gpa, parent_guard));
                continue;
            };

            const key = try std.fmt.allocPrint(gpa, "{s}\n{s}", .{ signal, entry.key_ptr.* });
            const gop = try extending.getOrPut(gpa, key);
            if (!gop.found_existing) gop.value_ptr.* = boolField(child_guard.*, "extend_super");
            if (!gop.value_ptr.*) continue;

            // Prepend the ancestor's functions to the ones collected so far.
            const funcs = try fieldPtr(child_guard, "funcs");
            const parent_funcs = (try field(parent_guard, "funcs")).array.items;
            var merged = std.json.Array.init(gpa);
            try merged.ensureTotalCapacity(parent_funcs.len + funcs.array.items.len);
            for (parent_funcs) |f| merged.appendAssumeCapacity(try deepCopy(gpa, f));
            merged.appendSliceAssumeCapacity(funcs.array.items);
            funcs.* = .{ .array = merged };

            gop.value_ptr.* = boolField(parent_guard, "extend_super");
        }
    }

    fn boolField(v: Value, name: []const u8) bool {
        const f = v.object.get(name) orelse return false;
        return f == .bool and f.bool;
    }

    fn merge_handlers(
        gpa: Allocator,
        parent_state: Value,
        child: *Value,
        extending: *std.StringHashMapUnmanaged(bool),
    ) !void {
        const child_signals = try fieldPtr(child, "signals");
        var sig_it = (try field(parent_state, "signals")).object.iterator();
        while (sig_it.next()) |entry| {
            if (child_signals.object.getPtr(entry.key_ptr.*)) |child_sig| {
                try merge_guards(gpa, entry.key_ptr.*, try field(entry.value_ptr.*, "guards"), try fieldPtr(child_sig, "guards"), extending);
            } else {
                try child_signals.object.put(gpa, entry.key_ptr.*, try deepCopy(gpa, entry.value_ptr.*));
            }
        }

        // Completion handlers live directly on the state; "\x00" can't be a
        // signal name.
        try merge_guards(gpa, "\x00", try field(parent_state, "guards"), try fieldPtr(child, "guards"), extending);
    }

    // ---------------------------------------------------------------------
    // 4. Transition expansion

    fn exit_path(self: *IR, gpa: Allocator, source: []const u8, lca: []const u8, path: *Path) !void {
        if (std.mem.eql(u8, source, TOP)) return;
        var s = source;
        while (!std.mem.eql(u8, s, lca)) {
            if (s.len == 0) return error.NoLCA;
            try path.append(gpa, .{ .state_id = s, .sys_signal = "exit" });
            s = try self.parent(s);
        }
    }

    /// Entry steps from (excluding) `from` down to (including) `target`.
    fn entry_path(self: *IR, gpa: Allocator, from: []const u8, target: []const u8, path: *Path) !void {
        if (std.mem.eql(u8, from, target)) return;

        var rev: Path = .empty;
        var s = target;
        while (true) {
            try rev.append(gpa, .{ .state_id = s, .sys_signal = "entry" });
            s = try self.parent(s);
            if (std.mem.eql(u8, s, from)) break;
            if (s.len == 0) return error.NoLCA;
        }
        while (rev.pop()) |step| try path.append(gpa, step);
    }

    /// Enter `target` from `from`, then follow initial transitions down to a
    /// leaf state.
    fn init_path(self: *IR, gpa: Allocator, from: []const u8, target: []const u8, path: *Path) !void {
        var f = from;
        var t = target;
        while (true) {
            try self.entry_path(gpa, f, t, path);
            try path.append(gpa, .{ .state_id = t, .sys_signal = "init" });
            const initial = str(try self.getState(t), "initial") catch "";
            if (initial.len == 0) return;
            f = t;
            t = initial;
        }
    }

    fn transition_path(self: *IR, gpa: Allocator, source: []const u8, target: []const u8, lca: []const u8) !Path {
        var path: Path = .empty;
        if (std.mem.eql(u8, target, TOP)) {
            try self.exit_path(gpa, source, TOP, &path);
        } else {
            try self.exit_path(gpa, source, lca, &path);
            try self.init_path(gpa, lca, target, &path);
        }
        return path;
    }

    /// Append the functions of a transition path to `funcs` and return the
    /// state the transition ends in.
    fn append_path_funcs(self: *IR, path: Path, funcs: *Value) !?[]const u8 {
        for (path.items) |step| {
            const state = try self.getState(step.state_id);
            const sig = try field(try field(state, "sys_signals"), step.sys_signal);
            const sig_funcs = sig.object.get("funcs") orelse continue;
            for (sig_funcs.array.items) |f| {
                if (f.array.items[0].string.len == 0) continue;
                try funcs.array.append(f);
            }
        }
        if (path.items.len == 0) return null;
        return path.items[path.items.len - 1].state_id;
    }

    fn expand_guard(self: *IR, gpa: Allocator, source: []const u8, guard: *Value) !void {
        const target = try str(guard.*, "target");
        if (target.len == 0) return;

        const path = try self.transition_path(gpa, source, target, try str(guard.*, "lca"));
        const final = try self.append_path_funcs(path, try fieldPtr(guard, "funcs")) orelse target;
        const final_state = try self.getState(final);

        // Deliberate deviation from Python: target is the leaf state actually
        // entered, not the one drawn in the diagram.
        try guard.object.put(gpa, "target", .{ .string = final });
        try guard.object.put(gpa, "target_title", try field(final_state, "title"));
        try guard.object.put(gpa, "target_type", try field(final_state, "type"));
        if (final_state.object.get("params")) |params| {
            try guard.object.put(gpa, "target_params", params);
        }
    }

    fn process_transitions(self: *IR, gpa: Allocator) !void {
        var it = self.states().iterator();
        while (it.next()) |entry| {
            const id = entry.key_ptr.*;
            const state = entry.value_ptr;
            if (try hasChildren(state.*)) continue;

            var sig_it = (try field(state.*, "signals")).object.iterator();
            while (sig_it.next()) |sig| {
                var guard_it = (try field(sig.value_ptr.*, "guards")).object.iterator();
                while (guard_it.next()) |g| try self.expand_guard(gpa, id, g.value_ptr);
            }

            var guard_it = (try field(state.*, "guards")).object.iterator();
            while (guard_it.next()) |g| try self.expand_guard(gpa, id, g.value_ptr);
        }

        // The only place where an init signal needs transition functions is
        // __top__: it initializes the whole machine.
        const top = try self.getStatePtr(TOP);
        const init_sig = try fieldPtr(try fieldPtr(top, "sys_signals"), "init");
        const target = try str(init_sig.*, "target");
        if (target.len == 0) return error.MissingInitialTransition;

        const path = try self.transition_path(gpa, TOP, target, try str(init_sig.*, "lca"));
        const final = try self.append_path_funcs(path, try fieldPtr(init_sig, "funcs")) orelse target;
        try init_sig.object.put(gpa, "target", .{ .string = final });
        try init_sig.object.put(gpa, "target_title", try field(try self.getState(final), "title"));
    }

    // ---------------------------------------------------------------------
    // 5./6. Cleanup

    fn delete_non_leaf_states(self: *IR) !void {
        const s = self.states();
        var i: usize = 0;
        while (i < s.count()) {
            const state = &s.values()[i];
            if ((try str(state.*, "parent")).len == 0) {
                i += 1;
            } else if (try hasChildren(state.*)) {
                s.orderedRemoveAt(i);
            } else {
                state.object.getPtr("parent").?.* = .{ .string = TOP };
                i += 1;
            }
        }
    }

    fn resolve_parent_titles(self: *IR, gpa: Allocator) !void {
        for (self.states().values()) |*state| {
            const p = try str(state.*, "parent");
            if (p.len == 0) continue;
            try state.object.put(gpa, "parent_title", try field(try self.getState(p), "title"));
        }
    }

    /// A transition from a state to itself is turned into an internal
    /// transition: the target is cleared, the functions are kept.
    fn remove_unnecessary_transitions(self: *IR, gpa: Allocator) !void {
        for (self.states().values()) |*state| {
            const title = try str(state.*, "title");
            var sig_it = (try field(state.*, "signals")).object.iterator();
            while (sig_it.next()) |sig| {
                var guard_it = (try field(sig.value_ptr.*, "guards")).object.iterator();
                while (guard_it.next()) |g| {
                    const guard = g.value_ptr;
                    if (!std.mem.eql(u8, try str(guard.*, "target_title"), title)) continue;
                    try guard.object.put(gpa, "target", .{ .string = "" });
                    try guard.object.put(gpa, "target_title", .{ .string = "" });
                }
            }
        }
    }

    fn remove_initial_states(self: *IR) !void {
        const s = self.states();
        var i: usize = 0;
        while (i < s.count()) {
            if (std.mem.eql(u8, try str(s.values()[i], "type"), "initial")) {
                s.orderedRemoveAt(i);
            } else {
                i += 1;
            }
        }
    }

    /// Copy the non-empty notes. Function notes are keyed "func()" in the
    /// drawing, the IR uses the bare name.
    fn copy_notes(self: *IR, gpa: Allocator, data: Value) !void {
        const src = data.object.get("notes") orelse return;
        if (src != .object) return;
        const dst = try fieldPtr(&self.data, "notes");

        var it = src.object.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const note = switch (entry.value_ptr.*) {
                .string => |s| s,
                else => continue,
            };
            if (note.len == 0) continue;

            if (std.mem.endsWith(u8, key, "()")) {
                try dst.object.put(gpa, key[0 .. key.len - 2], .{ .string = note });
            } else {
                try dst.object.put(gpa, key, .{ .string = std.mem.trim(u8, note, " \t\r\n") });
            }
        }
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
    _ = @import("render.zig");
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

    try expectStringList(&.{ "ENTER", "SPACE" }, ir.data.object.get("user_signals").?);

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

fn expectFuncs(expected: []const []const u8, guard: Value) !void {
    const funcs = (try field(guard, "funcs")).array.items;
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(std.testing.allocator);
    for (funcs) |f| try names.append(std.testing.allocator, f.array.items[0].string);
    try std.testing.expectEqualDeep(expected, names.items);
}

test "codegen: /+ extends the ancestors' handlers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    // top > A > B > C, and top > A > D
    const drawing =
        \\{"data": {"states": {
        \\  "__top__": {"title": "__top__", "text": [], "connectors": [], "parent": null,
        \\              "children": ["i", "a"], "type": "top"},
        \\  "i": {"title": "i", "text": [], "connectors": ["ci"], "parent": "__top__", "children": [],
        \\        "type": "initial"},
        \\  "a": {"title": "A", "connectors": ["ca"], "parent": "__top__", "children": ["b", "d"], "type": "normal",
        \\        "text": ["SIG/ a()", "OTHER/ ao()", "[g()]/ ga()"]},
        \\  "b": {"title": "B", "connectors": [], "parent": "a", "children": ["c"], "type": "normal",
        \\        "text": ["SIG/+ b()", "OTHER/ bo()"]},
        \\  "c": {"title": "C", "connectors": [], "parent": "b", "children": [], "type": "normal",
        \\        "text": ["SIG/+ c()", "OTHER/+ co()", "[g()]/+ gc()"]},
        \\  "d": {"title": "D", "connectors": [], "parent": "a", "children": [], "type": "normal",
        \\        "text": ["SIG/ d()"]}
        \\}, "connectors": {
        \\  "ci": {"parent": "i", "dir": "out", "transition": "t"},
        \\  "ca": {"parent": "a", "dir": "in", "transition": "t"}
        \\}, "transitions": {"t": {"start": "ci", "end": "ca", "label": ""}}, "notes": {}}}
    ;
    const json = try std.json.parseFromSlice(Value, gpa, drawing, .{});

    var ir: IR = try IR.init(gpa);
    try ir.process(gpa, json.value);

    const c = try ir.getState("c");
    const c_sigs = try field(c, "signals");
    // A's and B's functions first, outermost first.
    try expectFuncs(&.{ "a", "b", "c" }, try field(try field(c_sigs.object.get("SIG").?, "guards"), ""));
    // B's OTHER has no "/+", so A's is hidden.
    try expectFuncs(&.{ "bo", "co" }, try field(try field(c_sigs.object.get("OTHER").?, "guards"), ""));
    // Completion handler: B has none and is skipped.
    try expectFuncs(&.{ "ga", "gc" }, try field(try field(c, "guards"), "g()"));

    // Without "/+" the state's own handler replaces the parent's.
    const d = try ir.getState("d");
    try expectFuncs(&.{"d"}, try field(try field(try field(try field(d, "signals"), "SIG"), "guards"), ""));
    try expectFuncs(&.{"ao"}, try field(try field(try field(try field(d, "signals"), "OTHER"), "guards"), ""));
}

test "codegen: [not g()] does not hide an inherited [g()]" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    // top > P > C
    const drawing =
        \\{"data": {"states": {
        \\  "__top__": {"title": "__top__", "text": [], "connectors": [], "parent": null,
        \\              "children": ["i", "p"], "type": "top"},
        \\  "i": {"title": "i", "text": [], "connectors": ["ci"], "parent": "__top__", "children": [],
        \\        "type": "initial"},
        \\  "p": {"title": "P", "connectors": ["cp"], "parent": "__top__", "children": ["c"], "type": "normal",
        \\        "text": ["SIG [g()]/ pg()", "[h()]/ ph()"]},
        \\  "c": {"title": "C", "connectors": [], "parent": "p", "children": [], "type": "normal",
        \\        "text": ["SIG [not g()]/ cg()", "[not h()]/ ch()"]}
        \\}, "connectors": {
        \\  "ci": {"parent": "i", "dir": "out", "transition": "t"},
        \\  "cp": {"parent": "p", "dir": "in", "transition": "t"}
        \\}, "transitions": {"t": {"start": "ci", "end": "cp", "label": ""}}, "notes": {}}}
    ;
    const json = try std.json.parseFromSlice(Value, gpa, drawing, .{});

    var ir: IR = try IR.init(gpa);
    try ir.process(gpa, json.value);

    const c = try ir.getState("c");
    const sig_guards = try field(try field(try field(c, "signals"), "SIG"), "guards");
    try expectFuncs(&.{"cg"}, try field(sig_guards, "not g()"));
    try expectFuncs(&.{"pg"}, try field(sig_guards, "g()"));
    const completion = try field(c, "guards");
    try expectFuncs(&.{"ch"}, try field(completion, "not h()"));
    try expectFuncs(&.{"ph"}, try field(completion, "h()"));
}
