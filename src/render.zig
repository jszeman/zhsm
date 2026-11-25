//! Render a Jinja template with the IR, the same way the old Python
//! generator did: the IR is passed as `data`, with trim_blocks and
//! lstrip_blocks enabled.

const std = @import("std");
const jinja = @import("vibe_jinja");

const Allocator = std.mem.Allocator;

/// Render `source` with `data` bound to the template variable `data`.
/// `name` is only used in error messages. Returns the rendered text,
/// allocated with `gpa` (use an arena).
pub fn render(gpa: Allocator, source: []const u8, name: []const u8, data: std.json.Value) ![]const u8 {
    var env = jinja.Environment.init(gpa);
    defer env.deinit();

    // Like Jinja2, line endings are normalized to "\n". vibe_jinja has
    // trim_blocks/lstrip_blocks settings but its lexer ignores them, so they
    // are applied to the source here.
    const normalized = try normalizeNewlines(gpa, source);
    const template = try env.fromString(try applyBlockWhitespace(gpa, normalized), name);

    var vars = std.StringHashMap(jinja.Value).init(gpa);
    defer vars.deinit();
    try vars.put("data", try jinja.json_value.toValue(gpa, data));

    var ctx = try jinja.context.Context.init(&env, vars, name, gpa);
    defer ctx.deinit();

    var compiled = try jinja.compiler.compile(&env, template, name, gpa);
    defer compiled.deinit();

    return compiled.render(&ctx, gpa);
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
pub fn applyBlockWhitespace(gpa: Allocator, src: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(gpa, src.len);
    var i: usize = 0;

    while (i < src.len) {
        if (i + 1 >= src.len or src[i] != '{' or (src[i + 1] != '%' and src[i + 1] != '#' and src[i + 1] != '{')) {
            try out.append(gpa, src[i]);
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
                if (n == i or src[i - n - 1] == '\n') out.shrinkRetainingCapacity(out.items.len - n);
            }
        }

        const end = findTagEnd(src, start, close, kind != '#') orelse {
            // Unterminated tag: leave it to the template engine to report.
            try out.appendSlice(gpa, src[i..]);
            break;
        };

        var body_end = end;
        const keep_newline = kind != '{' and end > start and src[end - 1] == '+';
        if (keep_newline) body_end -= 1;

        try out.appendSlice(gpa, src[i .. i + 2]);
        try out.appendSlice(gpa, src[start..body_end]);
        try out.appendSlice(gpa, close);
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

    return out.toOwnedSlice(gpa);
}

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
        try applyBlockWhitespace(gpa, "  {% if x %}\na\n\t{# c #}\nb {{ v }}\n  x {% y %}\n{% z \"%}\" %}\n  {%+ k %}\n  {% m +%}\n"),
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
    , "test", data);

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
    try std.testing.expectEqualStrings(expected, try render(gpa, source, "test", data));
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
