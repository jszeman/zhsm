//! Render a Jinja template with the IR, the same way the old Python
//! generator did: the IR is passed as `data`, with trim_blocks and
//! lstrip_blocks enabled.

const std = @import("std");
const jinja = @import("vibe_jinja");

const Allocator = std.mem.Allocator;

/// Why rendering failed, when the template engine knows more than the
/// error code.
pub const Diagnostic = struct {
    /// Line in the template source (1-based), 0 if unknown.
    line: usize = 0,
    message: []const u8 = "",
};

/// Render `source` with `data` bound to the template variable `data`.
/// `name` is only used in error messages. Returns the rendered text,
/// allocated with `gpa` (use an arena). On a syntax error, `diag` (if
/// given) says where and what is wrong.
pub fn render(gpa: Allocator, source: []const u8, name: []const u8, data: std.json.Value, diag: ?*Diagnostic) ![]const u8 {
    var env = jinja.Environment.init(gpa);
    defer env.deinit();

    // Like Jinja2, line endings are normalized to "\n". vibe_jinja has
    // trim_blocks/lstrip_blocks settings but its lexer ignores them, so they
    // are applied to the source here.
    const normalized = try normalizeNewlines(gpa, source);
    var source_lines: std.ArrayList(u32) = .empty;
    const processed = try applyBlockWhitespace(gpa, normalized, &source_lines);
    const template = env.fromString(processed, name) catch |err| {
        if (diag) |d| if (env.last_syntax_error) |info| {
            d.* = .{
                .line = sourceLine(processed, source_lines.items, info.lineno, info.column),
                .message = try gpa.dupe(u8, info.message()),
            };
        };
        return err;
    };

    var vars = std.StringHashMap(jinja.Value).init(gpa);
    defer vars.deinit();
    try vars.put("data", try jinja.json_value.toValue(gpa, data));

    var ctx = try jinja.context.Context.init(&env, vars, name, gpa);
    defer ctx.deinit();

    var compiled = try jinja.compiler.compile(&env, template, name, gpa);
    defer compiled.deinit();

    return compiled.render(&ctx, gpa);
}

/// Line in the original template of line `lineno`, column `column` (both
/// 1-based, 0 if unknown) of `processed`, the output of
/// applyBlockWhitespace. `source_lines` maps its bytes to source lines.
fn sourceLine(processed: []const u8, source_lines: []const u32, lineno: usize, column: usize) usize {
    if (lineno == 0 or source_lines.len == 0) return 0;
    var offset: usize = 0;
    for (1..lineno) |_| {
        offset = (std.mem.indexOfScalarPos(u8, processed, offset, '\n') orelse return 0) + 1;
    }
    if (column > 0) offset += column - 1;
    // An unexpected end of template is past the last byte.
    return source_lines[@min(offset, source_lines.len - 1)];
}

/// Convert "\r\n" and lone "\r" line endings to "\n".
fn normalizeNewlines(gpa: Allocator, src: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, src, '\r') == null) return src;
    var out: std.ArrayList(u8) = try .initCapacity(gpa, src.len);
    var i: usize = 0;
    while (i < src.len) : (i += 1) {
        if (src[i] == '\r') {
            out.appendAssumeCapacity('\n');
            if (i + 1 < src.len and src[i + 1] == '\n') i += 1;
        } else {
            out.appendAssumeCapacity(src[i]);
        }
    }
    return out.items;
}

test "normalizeNewlines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("a\nb\nc\n", try normalizeNewlines(arena.allocator(), "a\r\nb\rc\n"));
}

/// Apply Jinja's `lstrip_blocks` and `trim_blocks` to a template source:
///  - spaces and tabs between the start of a line and a block or comment tag
///    (`{%`, `{#`) are removed, unless the tag starts with `{%+`/`{#+`;
///  - the first newline after a block or comment tag (`%}`, `#}`) is
///    removed, unless the tag ends with `+%}`/`+#}`.
/// Variable tags (`{{ }}`) are left alone. The `+` markers are removed,
/// `-` markers are left for the template engine.
/// If `source_lines` is given, it gets the source line (1-based) of each
/// byte of the result, for error messages.
pub fn applyBlockWhitespace(gpa: Allocator, src: []const u8, source_lines: ?*std.ArrayList(u32)) ![]const u8 {
    var out: Output = .{ .src = src, .lines = source_lines };
    try out.bytes.ensureTotalCapacity(gpa, src.len);
    var i: usize = 0;

    while (i < src.len) {
        if (i + 1 >= src.len or src[i] != '{' or (src[i + 1] != '%' and src[i + 1] != '#' and src[i + 1] != '{')) {
            try out.copy(gpa, i, i + 1);
            i += 1;
            continue;
        }

        const kind = src[i + 1];
        const close: []const u8 = switch (kind) {
            '%' => "%}",
            '#' => "#}",
            else => "}}",
        };

        var start = i + 2;
        if (kind != '{') {
            if (start < src.len and src[start] == '+') {
                start += 1;
            } else {
                // lstrip_blocks: drop the line's indentation if only
                // whitespace precedes the tag in the source. That
                // whitespace was copied verbatim, so it ends the output.
                var n: usize = 0;
                while (n < i and (src[i - n - 1] == ' ' or src[i - n - 1] == '\t')) n += 1;
                if (n == i or src[i - n - 1] == '\n') out.shrink(n);
            }
        }

        const end = findTagEnd(src, start, close, kind != '#') orelse {
            // Unterminated tag: leave it to the template engine to report.
            try out.copy(gpa, i, src.len);
            break;
        };

        var body_end = end;
        const keep_newline = kind != '{' and end > start and src[end - 1] == '+';
        if (keep_newline) body_end -= 1;

        try out.copy(gpa, i, i + 2);
        try out.copy(gpa, start, body_end);
        try out.copy(gpa, end, end + close.len);
        i = end + close.len;

        // trim_blocks: drop the newline right after a block or comment tag.
        if (kind != '{' and !keep_newline) {
            if (std.mem.startsWith(u8, src[i..], "\r\n")) {
                i += 2;
            } else if (i < src.len and src[i] == '\n') {
                i += 1;
            }
        }
    }

    return out.bytes.toOwnedSlice(gpa);
}

/// applyBlockWhitespace's output, with the source line of each byte.
const Output = struct {
    src: []const u8,
    bytes: std.ArrayList(u8) = .empty,
    lines: ?*std.ArrayList(u32),
    /// Source line of `src[pos]`.
    line: u32 = 1,
    pos: usize = 0,

    /// Append `src[from..to]`. Calls never go back in `src`.
    fn copy(self: *Output, gpa: Allocator, from: usize, to: usize) !void {
        try self.bytes.appendSlice(gpa, self.src[from..to]);
        const lines = self.lines orelse return;
        for (from..to) |p| {
            while (self.pos < p) : (self.pos += 1) {
                if (self.src[self.pos] == '\n') self.line += 1;
            }
            try lines.append(gpa, self.line);
        }
    }

    fn shrink(self: *Output, n: usize) void {
        self.bytes.shrinkRetainingCapacity(self.bytes.items.len - n);
        if (self.lines) |lines| lines.shrinkRetainingCapacity(lines.items.len - n);
    }
};

/// Index of `close` at or after `from`, skipping quoted strings if
/// `strings` is set.
fn findTagEnd(src: []const u8, from: usize, close: []const u8, strings: bool) ?usize {
    var j = from;
    var quote: ?u8 = null;
    while (j < src.len) : (j += 1) {
        const c = src[j];
        if (quote) |q| {
            if (c == '\\') {
                j += 1;
            } else if (c == q) {
                quote = null;
            }
        } else if (strings and (c == '"' or c == '\'')) {
            quote = c;
        } else if (std.mem.startsWith(u8, src[j..], close)) {
            return j;
        }
    }
    return null;
}

test "applyBlockWhitespace" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    try std.testing.expectEqualStrings(
        "{% if x %}a\n{# c #}b {{ v }}\n  x {% y %}{% z \"%}\" %}  {% k %}{% m %}\n",
        try applyBlockWhitespace(gpa, "  {% if x %}\na\n\t{# c #}\nb {{ v }}\n  x {% y %}\n{% z \"%}\" %}\n  {%+ k %}\n  {% m +%}\n", null),
    );
}

test "render: trim and lstrip blocks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    const data = try std.json.parseFromSliceLeaky(std.json.Value, gpa,
        \\{"items": ["a", "b"]}
    , .{});

    const out = try render(gpa,
        \\{% for i in data["items"] %}
        \\    {% if i %}
        \\x{{ i }}
        \\    {% endif %}
        \\{% endfor %}
        \\
    , "test", data, null);

    try std.testing.expectEqualStrings("xa\nxb\n", out);
}

fn expectRender(expected: []const u8, source: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    const data = try std.json.parseFromSliceLeaky(std.json.Value, gpa,
        \\{"m": {"b": {"t": "y"}, "c": {"t": "x"}, "a": {"t": "z"}},
        \\ "l": ["b", "a"], "note": "one\n\ntwo\n",
        \\ "f": [295.0, -165.0, 38.000000000000014, 0.5, 1e16, 1.5e-5, 3]}
    , .{});
    try std.testing.expectEqualStrings(expected, try render(gpa, source, "test", data, null));
}

// The following cover the patches in deps/vibe_jinja (see VENDORED.md).

test "render: dicts keep insertion order" {
    try expectRender("bca", "{% for k, v in data.m.items() %}{{ k }}{% endfor %}");
    try expectRender("bca", "{% for k in data.m %}{{ k }}{% endfor %}");
}

test "render: dict keys() and values()" {
    try expectRender("bca", "{% for k in data.m.keys() %}{{ k }}{% endfor %}");
    try expectRender("abc", "{% for k in data.m.keys() | sort %}{{ k }}{% endfor %}");
    try expectRender("yxz", "{% for v in data.m.values() %}{{ v.t }}{% endfor %}");
    try expectRender("y", "{% for v in data.m.values() if v.t == 'y' %}{{ v.t }}{% endfor %}");
}

test "render: str.join" {
    try expectRender("b, a", "{{ ', '.join(data.l) }}");
}

test "render: sort keyword arguments" {
    try expectRender("xyz", "{% for v in data.m.values() | sort(attribute='t') %}{{ v.t }}{% endfor %}");
    try expectRender("ab", "{% for v in data.l | sort(reverse=false) %}{{ v }}{% endfor %}");
    try expectRender("ba", "{% for v in data.l | sort(reverse=true) %}{{ v }}{% endfor %}");
    // A missing attribute keeps the original order (stable sort).
    try expectRender("bca", "{% for k, v in data.m.items() | sort(attribute='t') %}{{ k }}{% endfor %}");
}

test "render: floats print like Python" {
    try expectRender(
        "295.0 -165.0 38.000000000000014 0.5 1e+16 1.5e-05 3 ",
        "{% for f in data.f %}{{ f }} {% endfor %}",
    );
    try expectRender("2950.0", "{{ data.f[0] * 10 }}");
}

test "render: indent" {
    try expectRender("one\n\n        two\n", "{{ data.note | indent(width=8) }}");
    try expectRender("one\n\n  two\n", "{{ data.note | indent(2) }}");
    try expectRender("--one\n--\n--two\n", "{{ data.note | indent('--', first=true, blank=true) }}");
}

fn expectSyntaxError(line: usize, message: []const u8, source: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    const data = try std.json.parseFromSliceLeaky(std.json.Value, gpa,
        \\{"l": ["b", "a"]}
    , .{});
    var diag: Diagnostic = .{};
    try std.testing.expectError(error.SyntaxError, render(gpa, source, "test", data, &diag));
    try std.testing.expectEqualStrings(message, diag.message);
    try std.testing.expectEqual(line, diag.line);
}

// Syntax errors used to be skipped, rendering an empty output (see the
// "vendored patch" notes in deps/vibe_jinja/src/parser.zig).

test "render: unclosed variable tag" {
    try expectSyntaxError(2, "unexpected '}'", "{% for x in data.l %}\n{{ x }\n{% endfor %}");
}

test "render: missing endfor" {
    try expectSyntaxError(2, "'for' is not closed: expected 'else' or 'endfor'", "\n{% for x in data.l %}{{ x }}\n");
    try expectSyntaxError(1, "'for' is not closed: expected 'endfor'", "{% for x in data.l %}{% else %}\n");
}

test "render: missing endif" {
    try expectSyntaxError(1, "'if' is not closed: expected 'elif', 'else' or 'endif'", "{% if data.l %}\nx\n");
    try expectSyntaxError(3, "'if' is not closed: expected 'endif'", "\n\n{% if data.l %}{% else %}x\n");
}

test "render: if without condition" {
    try expectSyntaxError(1, "unexpected '%}'", "{% if %}x{% endif %}");
}

test "render: unknown filter" {
    try expectSyntaxError(3, "no filter named 'nosuchfilter'", "{% if data.l %}\n{% endif %}\n{{ data.l | nosuchfilter }}");
}

test "render: unknown and stray tags" {
    try expectSyntaxError(2, "unknown tag 'endfro'", "{% for x in data.l %}{{ x }}\n{% endfro %}");
    try expectSyntaxError(1, "unexpected tag 'endif'", "x{% endif %}");
}
